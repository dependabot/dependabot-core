# typed: strong
# frozen_string_literal: true

require "json"
require "pathname"
require "toml-rb"
require "sorbet-runtime"
require "excon"
require "dependabot/registry_client"
require "dependabot/python/language_version_manager"
require "dependabot/python/name_normaliser"
require "dependabot/python/native_helpers"
require "dependabot/python/package/package_registry_finder"
require "dependabot/python/update_checker"
require "dependabot/python/update_checker/latest_version_finder"
require "dependabot/python/file_parser/python_requirement_parser"
require "dependabot/python/file_parser/pyproject_document"
require "dependabot/python/marker_evaluator"

module Dependabot
  module Python
    class UpdateChecker
      # This resolver intentionally co-locates resolution, marker handling, and
      # constraints matching to keep compatibility decisions in one place.
      # rubocop:disable-next Metrics/ClassLength
      class PipVersionResolver
        extend T::Sig

        Plan = T.type_alias { T::Hash[String, [String, String]] }
        PeerIgnores = T.type_alias { T.proc.params(dep: Dependabot::Dependency).returns(T::Array[String]) }
        PeerAdvisories = T.type_alias do
          T.proc.params(dep: Dependabot::Dependency).returns(T::Array[Dependabot::SecurityAdvisory])
        end
        CONSTRAINT_PACKAGE_MANAGERS = T.let(%w(pip uv).freeze, T::Array[String])

        sig do
          params(
            dependency: Dependabot::Dependency,
            dependency_files: T::Array[Dependabot::DependencyFile],
            credentials: T::Array[Dependabot::Credential],
            ignored_versions: T::Array[String],
            security_advisories: T::Array[Dependabot::SecurityAdvisory],
            update_cooldown: T.nilable(Dependabot::Package::ReleaseCooldownOptions),
            raise_on_ignored: T::Boolean,
            dependency_group: T.nilable(Dependabot::DependencyGroup)
          ).void
        end
        def initialize(
          dependency:,
          dependency_files:,
          credentials:,
          ignored_versions:,
          security_advisories:,
          update_cooldown: nil,
          raise_on_ignored: false,
          dependency_group: nil
        )
          @dependency = dependency
          @dependency_files = dependency_files
          @credentials = credentials
          @ignored_versions = ignored_versions
          @security_advisories = security_advisories
          @update_cooldown = update_cooldown
          @raise_on_ignored = raise_on_ignored
          @dependency_group = dependency_group
          @annotated_constraints = T.let(nil, T.nilable(T::Array[Dependabot::DependencyFile]))
          @latest_version_finder = T.let(nil, T.nilable(LatestVersionFinder))
          @python_requirement_parser = T.let(nil, T.nilable(FileParser::PythonRequirementParser))
          @language_version_manager = T.let(nil, T.nilable(LanguageVersionManager))
          @marker_evaluator = T.let(nil, T.nilable(Dependabot::Python::MarkerEvaluator))
          @registry_json_urls = T.let(nil, T.nilable(T::Array[String]))
          @transitive_requirements_cache = T.let({}, T::Hash[String, T::Array[String]])
          @transitive_requirement_available_cache = T.let({}, T::Hash[String, T::Boolean])
          @constraints_files = T.let(nil, T.nilable(T::Array[String]))
          @constraints_file_basenames = T.let(nil, T.nilable(T::Array[String]))
          @requirement_file_directories = T.let(nil, T.nilable(T::Array[String]))
          @pyproject_document_cache = T.let({}, T::Hash[String, FileParser::PyprojectDocument])
        end

        sig { returns(T.nilable(Dependabot::Version)) }
        def latest_resolvable_version
          candidate = latest_version_finder.latest_version(language_version: language_version_manager.python_version)
          standalone_candidate(candidate, security: false) if candidate
        end

        sig { returns(T.nilable(Dependabot::Version)) }
        def latest_resolvable_version_with_no_unlock
          latest_version_finder
            .latest_version_with_no_unlock(language_version: language_version_manager.python_version)
        end

        sig { returns(T.nilable(Dependabot::Version)) }
        def lowest_resolvable_security_fix_version
          candidate = latest_version_finder
                      .lowest_security_fix_version(language_version: language_version_manager.python_version)
          standalone_candidate(candidate, security: true) if candidate
        end

        sig do
          params(group: Dependabot::DependencyGroup, ignored: PeerIgnores, advisories: PeerAdvisories)
            .returns(T::Array[Dependency])
        end
        def grouped_updates(group, ignored, advisories)
          return [] if annotated_constraints.empty?

          security = security_advisories.any? { |adv| adv.vulnerable?(T.must(dependency.numeric_version)) }
          eligible_candidates(security: security).each do |version|
            next unless compatible_with_pinned_pyproject_dependencies?(version)

            plan = constraint_plan(version)
            next unless plan&.any?

            peers = planned_peers(plan, group, ignored, advisories)
            lead = update_pin(dependency, version.to_s)
            return [lead, *peers] if lead && peers.size == plan.size
          end
          []
        end

        private

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def annotated_constraints
          @annotated_constraints ||=
            if CONSTRAINT_PACKAGE_MANAGERS.include?(dependency.package_manager) && dependency.numeric_version
              files = applicable_constraint_files
              files.any? { |file| file.content.to_s.match?(/#\s+via\b/) } ? files : []
            else
              []
            end
        end

        # Pip installs every file reachable through `-c` from the same root together, so pins in
        # ancestors, siblings and nested includes can all constrain each other.
        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def applicable_constraint_files
          paths = (requirement_files_for_dependency + pyproject_constraints_for_dependency)
                  .map { |path| normalize_path(path) }.uniq
          loop do
            new_paths = local_requirement_files.flat_map do |file|
              name = normalize_path(file.name)
              includes = requirement_constraints_from_file(file).map { |path| normalize_path(path) }
              paths.include?(name) || includes.intersect?(paths) ? [name, *includes] : []
            end.uniq - paths
            break if new_paths.empty?

            paths.concat(new_paths)
          end
          local_requirement_files.select { |file| paths.include?(normalize_path(file.name)) }
        end

        sig { returns(T::Array[String]) }
        def pyproject_constraints_for_dependency
          relevant_pyproject_files_for_dependency.flat_map do |pyproject|
            constraints_for_pyproject(pyproject)
          end
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def local_requirement_files
          dependency_files.select { |file| file.name.end_with?(".txt", ".in") }
        end

        sig { params(version: Dependabot::Version, security: T::Boolean).returns(T.nilable(Dependabot::Version)) }
        def standalone_candidate(version, security:)
          if annotated_constraints.empty?
            return version if compatible_with_pinned_pyproject_dependencies?(version)

            return nil
          end

          eligible_candidates(security: security).find do |candidate|
            compatible_with_pinned_pyproject_dependencies?(candidate) && constraint_plan(candidate) == {}
          end
        end

        sig { params(security: T::Boolean).returns(T::Array[Dependabot::Version]) }
        def eligible_candidates(security:)
          current = T.must(dependency.numeric_version)
          releases = latest_version_finder.eligible_releases(language_version: language_version_manager.python_version)
          versions = (releases || []).map(&:version).uniq.select { |version| version > current }.sort
          versions.reject! { |version| security_advisories.any? { |adv| adv.vulnerable?(version) } } if security
          # Bound native resolver work for projects with long release histories.
          (security ? versions : versions.reverse).first(5)
        end

        sig { params(version: Dependabot::Version).returns(T.nilable(Plan)) }
        def constraint_plan(version)
          @plans ||= T.let({}, T.nilable(T::Hash[String, T.nilable(Plan)]))
          key = version.to_s
          return @plans[key] if @plans.key?(key)

          indexes = Package::PackageRegistryFinder.new(
            dependency_files: dependency_files, credentials: credentials, dependency: dependency
          ).registry_urls
          result = SharedHelpers.run_helper_subprocess(
            command: "pyenv exec python3 #{NativeHelpers.python_helper_path}",
            function: "resolve_constraint_edges",
            args: [annotated_constraints.map(&:content), dependency.name, key, indexes,
                   helper_python_version, declared_python_requirements, group_baseline]
          )
          @plans[key] = T.cast(result, T.nilable(Plan))
        end

        sig { returns(String) }
        def helper_python_version
          exact = python_requirement_parser.user_specified_requirements.filter_map do |requirement|
            requirement.strip[/\A(?:===?\s*)?(\d+\.\d+\.\d+)\z/, 1]
          end
          exact.first || T.must(language_version_manager.python_version)
        end

        # The constraints may be installed on any Python the project declares, so markers are
        # evaluated across that range rather than only on the updater's interpreter.
        sig { returns(T::Array[String]) }
        def declared_python_requirements
          python_requirement_parser.user_specified_requirements.filter_map do |requirement|
            value = requirement.strip
            if value.match?(/\A\d+\.\d+\z/) then "==#{value}.*"
            elsif value.match?(/\A\d+\.\d+\.\d+\z/) then "==#{value}"
            elsif value.match?(/\A(?:[<>!~]|==)/) then value
            end
          end
        end

        # Versions before this group changed anything, so pins moved earlier in the group are
        # revalidated even when their `# via` annotations are stale.
        sig { returns(T::Hash[String, String]) }
        def group_baseline
          (@dependency_group&.dependencies || []).each_with_object({}) do |dep, baseline|
            version = dep.version
            baseline[dep.name] = version if version
          end
        end

        sig do
          params(plan: Plan, group: Dependabot::DependencyGroup, ignored: PeerIgnores, advisories: PeerAdvisories)
            .returns(T::Array[Dependency])
        end
        def planned_peers(plan, group, ignored, advisories)
          plan.filter_map do |name, (old, required)|
            peer = group.dependencies.find { |dep| NameNormaliser.normalise(dep.name) == name && dep.version == old }
            next unless peer && eligible_peer?(peer, required, ignored.call(peer), advisories.call(peer))

            update_pin(peer, required)
          end
        end

        sig do
          params(
            peer: Dependency,
            version: String,
            ignored: T::Array[String],
            advisories: T::Array[Dependabot::SecurityAdvisory]
          ).returns(T::Boolean)
        end
        def eligible_peer?(peer, version, ignored, advisories)
          # A companion must not move to a release its own advisories still mark as vulnerable.
          return false if advisories.any? { |advisory| advisory.vulnerable?(Python::Version.new(version)) }

          finder = LatestVersionFinder.new(
            dependency: peer,
            dependency_files: dependency_files,
            credentials: credentials,
            ignored_versions: ignored,
            cooldown_options: @update_cooldown,
            security_advisories: []
          )
          releases = finder.eligible_releases(language_version: language_version_manager.python_version)
          (releases || []).any? { |release| release.version.to_s == version }
        end

        sig { params(dep: Dependency, version: String).returns(T.nilable(Dependency)) }
        def update_pin(dep, version)
          files = annotated_constraints.map(&:name)
          old = Regexp.escape(T.must(dep.version))
          exact = /(?<![=])(?<op>===?\s*)#{old}(?=\s*(?:,|\z))/
          requirements = dep.requirements.map do |req|
            return nil if req.source

            value = req.requirement_string
            next req unless value

            unless files.include?(req.file) && value.match?(exact)
              return nil unless Python::Requirement.new(value).satisfied_by?(Python::Version.new(version))

              next req
            end

            replacement = value.sub(exact, "\\k<op>#{version}")
            return nil unless Python::Requirement.new(replacement).satisfied_by?(Python::Version.new(version))

            DependencyRequirement.create(req.merge(requirement: replacement))
          end
          return if requirements == dep.requirements

          Dependency.new(
            name: dep.name,
            version: version,
            previous_version: dep.version,
            requirements: requirements,
            previous_requirements: dep.requirements,
            package_manager: dep.package_manager,
            metadata: dep.metadata
          )
        end

        sig { returns(Dependabot::Dependency) }
        attr_reader :dependency

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        attr_reader :dependency_files

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig { returns(T::Array[String]) }
        attr_reader :ignored_versions

        sig { returns(T::Array[Dependabot::SecurityAdvisory]) }
        attr_reader :security_advisories

        sig { returns(LatestVersionFinder) }
        def latest_version_finder
          @latest_version_finder ||= LatestVersionFinder.new(
            dependency: dependency,
            dependency_files: dependency_files,
            credentials: credentials,
            ignored_versions: ignored_versions,
            raise_on_ignored: @raise_on_ignored,
            cooldown_options: @update_cooldown,
            security_advisories: security_advisories
          )
          @latest_version_finder
        end

        sig { returns(FileParser::PythonRequirementParser) }
        def python_requirement_parser
          @python_requirement_parser ||=
            FileParser::PythonRequirementParser.new(
              dependency_files: dependency_files
            )
        end

        sig { returns(LanguageVersionManager) }
        def language_version_manager
          @language_version_manager ||=
            LanguageVersionManager.new(
              python_requirement_parser: python_requirement_parser
            )
        end

        sig { returns(Dependabot::Python::MarkerEvaluator) }
        def marker_evaluator
          @marker_evaluator ||= Dependabot::Python::MarkerEvaluator.new
        end

        sig { params(candidate: Dependabot::Version).returns(T::Boolean) }
        def compatible_with_pinned_pyproject_dependencies?(candidate)
          return true unless constraints_dependency?

          pinned_dependencies = pinned_pyproject_dependencies
          return false if pinned_dependencies.none? && pyproject_scope_ambiguous_for_constraints?
          return true if pinned_dependencies.none?

          pinned_dependencies.all? do |name, version|
            requirements, metadata_available = transitive_requirement_for(name: name, version: version)
            next false unless metadata_available
            next true if requirements.empty?

            requirements.all? do |requirement|
              Python::Requirement.new(requirement).satisfied_by?(candidate)
            rescue Gem::Requirement::BadRequirementError
              # If one metadata requirement is unsupported, ignore it but still
              # enforce any other valid constraints for this dependency.
              true
            end
          end
        end

        sig { returns(T::Boolean) }
        def pyproject_scope_ambiguous_for_constraints?
          pyproject_files.length > 1 && relevant_pyproject_files_for_dependency.empty?
        end

        sig { returns(T::Boolean) }
        def constraints_dependency?
          normalized_requirement_files.any? do |raw_file, normalized_file|
            constraints_files.include?(normalized_file) ||
              (File.dirname(raw_file) == "." && constraints_file_basenames.include?(File.basename(normalized_file))) ||
              File.basename(normalized_file).start_with?("constraints")
          end
        end

        sig { returns(T::Array[[String, String]]) }
        def normalized_requirement_files
          dependency.requirements.filter_map do |req|
            raw_file = req.file
            next unless raw_file

            [raw_file, normalize_path(raw_file)]
          end
        end

        sig { returns(T::Array[[String, String]]) }
        def pinned_pyproject_dependencies
          pyprojects = relevant_pyproject_files_for_dependency
          return [] if pyprojects.empty?

          pyprojects.flat_map do |pyproject|
            pinned_pyproject_dependencies_for(pyproject)
          end.uniq
        end

        sig { params(pyproject: Dependabot::DependencyFile).returns(T::Array[[String, String]]) }
        def pinned_pyproject_dependencies_for(pyproject)
          pyproject_document_for(pyproject).pip_dependencies.filter_map do |entry|
            requirement_string, marker = split_requirement_and_marker(entry)
            next unless marker_satisfied_for_python?(marker)
            next if requirement_string.nil? || requirement_string.empty?

            parsed = requirement_string.match(
              /\A(?<name>[A-Za-z0-9][A-Za-z0-9._\-]*)(?:\[[^\]]+\])?\s*==\s*(?<version>[^\s]+)\z/
            )
            next unless parsed

            dep_name = NameNormaliser.normalise(T.must(parsed[:name]))
            next if dep_name == NameNormaliser.normalise(dependency.name)

            [dep_name, T.must(parsed[:version])]
          end
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def relevant_pyproject_files_for_dependency
          requirement_files = requirement_files_for_dependency
          relevant_pyprojects = pyproject_files.select do |pyproject|
            pyproject_matches_requirement_files?(pyproject: pyproject, requirement_files: requirement_files)
          end

          return relevant_pyprojects unless relevant_pyprojects.empty?

          fallback_pyproject_for_dependency
        end

        sig { returns(T::Array[String]) }
        def requirement_files_for_dependency
          normalized_requirement_files.map(&:last).uniq
        end

        sig { params(pyproject: Dependabot::DependencyFile, requirement_files: T::Array[String]).returns(T::Boolean) }
        def pyproject_matches_requirement_files?(pyproject:, requirement_files:)
          declared_constraints = constraints_for_pyproject(pyproject)
          declared_constraints.any? do |declared_constraint|
            declared_constraint_matches_requirement_files?(
              declared_constraint: declared_constraint,
              requirement_files: requirement_files
            )
          end
        end

        sig { params(declared_constraint: String, requirement_files: T::Array[String]).returns(T::Boolean) }
        def declared_constraint_matches_requirement_files?(declared_constraint:, requirement_files:)
          return true if requirement_files.include?(declared_constraint)

          !url_path?(declared_constraint) &&
            File.dirname(declared_constraint) == "." &&
            constraints_file_basenames.include?(File.basename(declared_constraint)) &&
            requirement_files.include?(File.basename(declared_constraint))
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def fallback_pyproject_for_dependency
          return [T.must(pyproject_files.first)] if pyproject_files.length == 1

          []
        end

        sig { params(name: String, version: String).returns([T::Array[String], T::Boolean]) }
        def transitive_requirement_for(name:, version:)
          cache_key = "#{name}@#{version}"
          if @transitive_requirements_cache.key?(cache_key)
            requirements = T.must(@transitive_requirements_cache[cache_key])
            available = T.must(@transitive_requirement_available_cache[cache_key])
            return [requirements, available]
          end

          response, metadata_available = dependency_metadata_response(name: name, version: version)
          unless response
            @transitive_requirements_cache[cache_key] = []
            @transitive_requirement_available_cache[cache_key] = metadata_available
            return [[], metadata_available]
          end

          requirements, metadata_available = requirements_for_target_dependency(response)

          @transitive_requirements_cache[cache_key] = requirements
          @transitive_requirement_available_cache[cache_key] = metadata_available
          [requirements, metadata_available]
        end

        sig { params(name: String, version: String).returns([T.nilable(Excon::Response), T::Boolean]) }
        def dependency_metadata_response(name:, version:)
          had_transport_error = T.let(false, T::Boolean)
          saw_not_found = T.let(false, T::Boolean)

          registry_json_urls.each do |registry_url|
            url = "#{registry_url}#{name}/#{version}/json/"
            response = Dependabot::RegistryClient.get(url: url)
            return [response, true] if response.status == 200

            if response.status == 404
              saw_not_found = true
            else
              had_transport_error = true
              Dependabot.logger.warn(
                "Unexpected python dependency metadata response #{response.status} for #{name}@#{version}"
              )
            end
          rescue Excon::Error::Timeout, Excon::Error::Socket, URI::InvalidURIError
            had_transport_error = true
            Dependabot.logger.warn("Failed to fetch python dependency metadata for #{name}@#{version}")
            next
          end

          [nil, saw_not_found && !had_transport_error]
        end

        sig { returns(T::Array[String]) }
        def registry_json_urls
          return @registry_json_urls if @registry_json_urls

          package_registry_urls = Package::PackageRegistryFinder.new(
            dependency_files: dependency_files,
            credentials: credentials,
            dependency: dependency
          ).registry_urls

          @registry_json_urls =
            package_registry_urls
            .map { |url| url.sub(%r{/simple/?$}i, "/pypi/") }
            .uniq

          @registry_json_urls
        end

        sig { params(response: Excon::Response).returns([T::Array[String], T::Boolean]) }
        def requirements_for_target_dependency(response)
          requires_dist = requires_dist_from_response(response)
          return [[], true] unless requires_dist

          parsed_requirements = requires_dist.filter_map do |requirement_string|
            parse_target_requirement(requirement_string)
          end.uniq

          [parsed_requirements, true]
        rescue JSON::ParserError
          Dependabot.logger.warn("Failed to parse python dependency metadata JSON response")
          [[], false]
        end

        sig { returns(T::Array[String]) }
        def constraints_files
          return @constraints_files if @constraints_files

          pyproject_constraints = pyproject_constraints_files
          requirement_constraints = requirement_constraint_declaration_files.flat_map do |file|
            requirement_constraints_from_file(file)
          end

          @constraints_files = (pyproject_constraints + requirement_constraints).map do |path|
            normalize_path(path)
          end.uniq
          @constraints_files
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def requirement_constraint_declaration_files
          requirement_paths = requirement_files_for_dependency
          directories = requirement_file_directories

          dependency_files.select do |file|
            next false unless requirements_manifest_file?(file)

            normalized_name = normalize_path(file.name)

            requirement_paths.include?(normalized_name) ||
              directories.include?(File.dirname(normalized_name))
          end
        end

        sig { params(file: Dependabot::DependencyFile).returns(T::Boolean) }
        def requirements_manifest_file?(file)
          basename = File.basename(normalize_path(file.name))
          return true if basename.start_with?("requirements")

          false
        end

        sig { returns(T::Array[String]) }
        def requirement_file_directories
          return @requirement_file_directories if @requirement_file_directories

          @requirement_file_directories = requirement_files_for_dependency.filter_map do |path|
            next if url_path?(path)

            File.dirname(path)
          end.uniq
          @requirement_file_directories
        end

        sig { returns(T::Array[String]) }
        def constraints_file_basenames
          return @constraints_file_basenames if @constraints_file_basenames

          counts = T.let(Hash.new(0), T::Hash[String, Integer])
          constraints_files.each do |path|
            next if url_path?(path)

            counts[File.basename(path)] = T.must(counts[File.basename(path)]) + 1
          end
          @constraints_file_basenames = counts.filter_map do |basename, count|
            basename if count == 1
          end
          @constraints_file_basenames
        end

        sig { returns(T::Array[String]) }
        def pyproject_constraints_files
          pyproject_files.flat_map do |pyproject|
            constraints_for_pyproject(pyproject)
          end
        end

        sig { params(pyproject: Dependabot::DependencyFile).returns(T::Array[String]) }
        def constraints_for_pyproject(pyproject)
          pyproject_document_for(pyproject).pip_constraint_paths.map do |path|
            resolve_constraint_path(path: path, declaring_file: pyproject)
          end
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def pyproject_files
          dependency_files.select do |file|
            File.basename(file.name) == "pyproject.toml"
          end
        end

        sig { params(file: Dependabot::DependencyFile).returns(T::Array[String]) }
        def requirement_constraints_from_file(file)
          content = file.content
          return [] unless content

          content.each_line.filter_map do |line|
            path = constraint_path_from_line(line)
            next unless path

            resolve_constraint_path(path: path.strip, declaring_file: file)
          end
        end

        sig { params(line: String).returns(T.nilable(String)) }
        def constraint_path_from_line(line)
          match = line.match(
            /^\s*(?:-c|--constraint)(?:\s+|=)(?:"(?<double>[^"]+)"|'(?<single>[^']+)'|(?<plain>[^\s'\"]+))/
          )
          return nil unless match

          T.must(match[:double] || match[:single] || match[:plain])
        end

        sig { params(path: String, declaring_file: Dependabot::DependencyFile).returns(String) }
        def resolve_constraint_path(path:, declaring_file:)
          return path if url_path?(path)
          return normalize_path(path) if Pathname.new(path).absolute?

          base_dir = File.dirname(declaring_file.name)
          return normalize_path(path) if base_dir == "."

          normalize_path(File.join(base_dir, path))
        end

        sig { params(path: String).returns(String) }
        def normalize_path(path)
          return path if url_path?(path)

          Pathname.new(path).cleanpath.to_s
        rescue ArgumentError
          path
        end

        sig { params(path: String).returns(T::Boolean) }
        def url_path?(path)
          path.match?(%r{\A[a-z][a-z0-9+.-]*://}i)
        end

        sig { params(response: Excon::Response).returns(T.nilable(T::Array[String])) }
        def requires_dist_from_response(response)
          body = T.cast(JSON.parse(response.body), T::Hash[String, Object])
          info_obj = body["info"]
          return nil unless info_obj.is_a?(Hash)

          requires_dist_obj = T.cast(info_obj["requires_dist"], T.nilable(Object))
          return nil unless requires_dist_obj.is_a?(Array)

          requires_dist_obj.filter_map do |entry|
            entry_obj = T.cast(entry, T.nilable(Object))
            entry_obj if entry_obj.is_a?(String)
          end
        end

        sig { params(requirement_string: String).returns(T.nilable(String)) }
        def parse_target_requirement(requirement_string)
          package_requirement, marker = split_requirement_and_marker(requirement_string)
          return nil unless marker_satisfied_for_python?(marker)
          return nil if package_requirement.nil?

          match = package_requirement.match(
            /\A(?<name>[A-Za-z0-9][A-Za-z0-9._\-]*)(?:\[[^\]]+\])?\s*(?:\((?<requirement>[^)]*)\))?\z/
          )
          return nil unless match

          return nil unless NameNormaliser.normalise(T.must(match[:name])) == NameNormaliser.normalise(dependency.name)

          match[:requirement]&.strip
        end

        sig { params(requirement_string: String).returns([T.nilable(String), T.nilable(String)]) }
        def split_requirement_and_marker(requirement_string)
          marker_evaluator.split_requirement_and_marker(requirement_string)
        end

        sig { params(marker: T.nilable(String)).returns(T::Boolean) }
        def marker_satisfied_for_python?(marker)
          return true if marker.nil? || marker.empty?
          return false unless marker.match?(/\bpython(?:_full)?_version\b/)

          marker_satisfied?(marker, language_version_manager.python_version)
        end

        sig { params(marker: String, python_version: String).returns(T::Boolean) }
        def marker_satisfied?(marker, python_version)
          marker_evaluator.marker_satisfied?(marker: marker, python_version: python_version)
        end

        sig { params(pyproject: Dependabot::DependencyFile).returns(FileParser::PyprojectDocument) }
        def pyproject_document_for(pyproject)
          cache_key = pyproject.name
          return T.must(@pyproject_document_cache[cache_key]) if @pyproject_document_cache.key?(cache_key)

          content = pyproject.content
          document =
            if content
              FileParser::PyprojectDocument.from_content(content)
            else
              FileParser::PyprojectDocument.new({})
            end

          @pyproject_document_cache[cache_key] = document
        rescue TomlRB::ParseError, TomlRB::ValueOverwriteError
          @pyproject_document_cache[pyproject.name] = FileParser::PyprojectDocument.new({})
        end
      end
    end
  end
end
