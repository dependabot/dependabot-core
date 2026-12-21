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
require "dependabot/python/package/package_registry_finder"
require "dependabot/python/update_checker"
require "dependabot/python/update_checker/latest_version_finder"
require "dependabot/python/file_parser/python_requirement_parser"
require "dependabot/python/file_parser/pyproject_document"
require "dependabot/python/marker_evaluator"
require "dependabot/python/requirement"

module Dependabot
  module Python
    class UpdateChecker
      # This resolver intentionally co-locates resolution, marker handling, and
      # constraints matching to keep compatibility decisions in one place.
      # rubocop:disable-next Metrics/ClassLength
      class PipVersionResolver
        extend T::Sig

        MetadataCache = T.type_alias { T::Hash[[T::Array[String], String, String], [T::Array[String], Symbol]] }
        Pin = T.type_alias { [String, String] }
        ConstraintScope = T.type_alias { [T::Array[String], T::Array[String], T.nilable(String)] }
        # Consume the name, extras, and whitespace without backtracking into the specifier.
        PACKAGE_SPECIFIER = /\A([a-z\d][a-z\d._-]*+)(?:\[[^\]]++\])?\s*+(?:\(([^)@]*+)\)|([<>=!~][^@]*+))?\z/i
        EXACT_PIN = /\A={2,3}\s*([^\s*,]+)\z/

        sig do
          params(
            dependency: Dependabot::Dependency,
            dependency_files: T::Array[Dependabot::DependencyFile],
            credentials: T::Array[Dependabot::Credential],
            ignored_versions: T::Array[String],
            security_advisories: T::Array[Dependabot::SecurityAdvisory],
            update_cooldown: T.nilable(Dependabot::Package::ReleaseCooldownOptions),
            raise_on_ignored: T::Boolean,
            pin_metadata_cache: MetadataCache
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
          pin_metadata_cache: {}
        )
          @dependency = dependency
          @dependency_files = dependency_files
          @credentials = credentials
          @ignored_versions = ignored_versions
          @security_advisories = security_advisories
          @update_cooldown = update_cooldown
          @raise_on_ignored = raise_on_ignored
          @latest_version_finder = T.let(nil, T.nilable(LatestVersionFinder))
          @python_requirement_parser = T.let(nil, T.nilable(FileParser::PythonRequirementParser))
          @language_version_manager = T.let(nil, T.nilable(LanguageVersionManager))
          @marker_evaluator = T.let(nil, T.nilable(Dependabot::Python::MarkerEvaluator))
          @constraint_pin_marker_evaluator = T.let(nil, T.nilable(Dependabot::Python::MarkerEvaluator))
          @registry_json_urls = T.let(nil, T.nilable(T::Array[String]))
          @pin_metadata_cache = pin_metadata_cache
          @constraints_files = T.let(nil, T.nilable(T::Array[String]))
          @constraints_file_basenames = T.let(nil, T.nilable(T::Array[String]))
          @pyproject_document_cache = T.let({}, T::Hash[String, FileParser::PyprojectDocument])
        end

        sig { returns(T.nilable(Dependabot::Version)) }
        def latest_resolvable_version
          candidate = latest_version_finder.latest_version(language_version: language_version_manager.python_version)
          return candidate if candidate.nil?
          return candidate if compatible_with_pins?(candidate)

          nil
        end

        sig { returns(T.nilable(Dependabot::Version)) }
        def latest_resolvable_version_with_no_unlock
          candidate = latest_version_finder
                      .latest_version_with_no_unlock(language_version: language_version_manager.python_version)
          return candidate unless dependency.package_manager == "pip" && candidate
          return candidate if compatible_with_pins?(candidate)

          nil
        end

        sig { returns(T.nilable(Dependabot::Version)) }
        def lowest_resolvable_security_fix_version
          candidate = latest_version_finder
                      .lowest_security_fix_version(language_version: language_version_manager.python_version)
          return candidate if candidate.nil?
          return candidate if compatible_with_pins?(candidate)

          nil
        end

        sig { params(security: T::Boolean).returns(T.nilable([String, Pin])) }
        def coupled_pins(security:)
          return unless dependency.package_manager == "pip" && constraints_dependency?

          python = language_version_manager.python_version
          candidate = if security
                        latest_version_finder.lowest_security_fix_version(language_version: python)
                      else
                        latest_version_finder.latest_version(language_version: python)
                      end
          current = dependency.numeric_version
          return unless candidate && current && candidate > current

          companion = required_companion(candidate)
          [candidate.to_s, companion] if companion
        end

        sig do
          params(updates: T::Array[Dependabot::Dependency], pyprojects: T::Array[Dependabot::DependencyFile])
            .returns(T::Boolean)
        end
        def compatible_coupled_updates?(updates, pyprojects)
          scopes = updates.flat_map do |update|
            constraint_scopes_for_requirement_files(dependency_requirement_files(update))
          end.uniq
          return false if scopes.empty?

          scopes.all? do |files, constraint_paths, pyproject_path|
            coupled_updates_compatible_in_scope?(updates, pyprojects, files, constraint_paths, pyproject_path)
          end
        end

        sig do
          params(
            updates: T::Array[Dependabot::Dependency],
            pyprojects: T::Array[Dependabot::DependencyFile],
            files: T::Array[String],
            constraint_paths: T::Array[String],
            pyproject_path: T.nilable(String)
          ).returns(T::Boolean)
        end
        def coupled_updates_compatible_in_scope?(updates, pyprojects, files, constraint_paths, pyproject_path)
          scoped_updates = updates.select do |update|
            dependency_requirement_files(update).intersect?(files)
          end
          return true if scoped_updates.empty?
          return false if pyproject_path.nil? && pyproject_scope_ambiguous_for_requirement_files?(files)

          names = scoped_updates.map(&:name)
          pins = constraint_pins_for_paths(constraint_paths).reject { |pin| names.include?(pin.first) }
          pins.concat(scoped_updates.map { |update| [update.name, T.must(update.version)] })
          pyproject_pins = pinned_pyproject_dependencies(
            updated_files: pyprojects,
            requirement_files: files,
            pyproject_path: pyproject_path
          )
          scoped_updates.all? { |update| pair_member_compatible?(update, pins, pyproject_pins) }
        end

        sig { params(version: String).returns(T::Boolean) }
        def eligible_pin_version?(version)
          candidate = Python::Version.new(version)
          return false if security_advisories.any? { |advisory| advisory.vulnerable?(candidate) }

          Array(latest_version_finder.eligible_releases(language_version: language_version_manager.python_version))
            .any? { |release| release.version == candidate }
        end

        private

        sig { params(candidate: Dependabot::Version).returns(T.nilable(Pin)) }
        def required_companion(candidate)
          conflicts = conflicting_pins(dependency.name, candidate, constraints_pins)
          return unless conflicts&.one?

          name, requirement = T.must(conflicts.first)
          version = exact_version(requirement)
          [name, version] if version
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

        sig { returns(Dependabot::Python::MarkerEvaluator) }
        def constraint_pin_marker_evaluator
          @constraint_pin_marker_evaluator ||=
            Dependabot::Python::MarkerEvaluator.new(non_python_markers_satisfied: true)
        end

        sig { params(candidate: Dependabot::Version).returns(T::Boolean) }
        def compatible_with_pins?(candidate)
          return true unless constraints_dependency?
          return false if pyproject_scope_ambiguous_for_constraints?

          pyproject_pins = pinned_pyproject_dependencies(
            updated_files: [],
            requirement_files: requirement_files_for_dependency,
            pyproject_path: nil
          )
          return false unless peers_accept?(dependency.name, candidate, pyproject_pins, required: true)
          return true unless dependency.package_manager == "pip"

          pins = constraints_pins.reject { |name, _| name == dependency.name }

          return false unless peers_accept?(dependency.name, candidate, pins, required: false)

          conflicts = conflicting_pins(dependency.name, candidate, pins + pyproject_pins, allow_simple_registry: true)
          conflicts&.empty? == true
        end

        sig do
          params(update: Dependabot::Dependency, constraints: T::Array[Pin], pyproject_pins: T::Array[Pin])
            .returns(T::Boolean)
        end
        def pair_member_compatible?(update, constraints, pyproject_pins)
          candidate = T.must(update.numeric_version)
          name = update.name
          return false if pyproject_pins.any? { |peer, pin| peer == name && Python::Version.new(pin) != candidate }

          peers_accept?(name, candidate, pyproject_pins, required: true) &&
            peers_accept?(name, candidate, constraints, required: false) &&
            conflicting_pins(name, candidate, constraints + pyproject_pins)&.empty? == true
        end

        sig do
          params(target: String, candidate: Dependabot::Version, pins: T::Array[Pin], required: T::Boolean)
            .returns(T::Boolean)
        end
        def peers_accept?(target, candidate, pins, required:)
          pins.all? do |name, version|
            next true if name == target

            entries, status = pin_metadata(name, version)
            next false if required && status == :unavailable

            entries.all? do |entry|
              parsed = parse_requirement(entry)
              !parsed || parsed.first != target || accepts_version?(parsed.last, candidate)
            end
          end
        end

        sig do
          params(name: String, candidate: Dependabot::Version, pins: T::Array[Pin], allow_simple_registry: T::Boolean)
            .returns(T.nilable(T::Array[Pin]))
        end
        def conflicting_pins(name, candidate, pins, allow_simple_registry: false)
          return [] if pins.none? { |peer, _| peer != name }

          entries, status = pin_metadata(name, candidate.to_s)
          # Simple indexes need not implement release JSON. Keep the existing update path only
          # for a release listed exclusively by those indexes, not for transport failures.
          return [] if status == :not_found && allow_simple_registry && simple_registry_release?(candidate)

          return unless status == :found

          conflicts_in(entries, pins)
        end

        sig { params(entries: T::Array[String], pins: T::Array[Pin]).returns(T::Array[Pin]) }
        def conflicts_in(entries, pins)
          entries.filter_map do |entry|
            parsed = parse_requirement(entry)
            next unless parsed

            peer, requirement = parsed
            if pins.any? { |pin_name, version| pin_name == peer && !accepts_version?(requirement, Python::Version.new(version)) }
              parsed
            end
          end
        end

        sig { params(candidate: Dependabot::Version).returns(T::Boolean) }
        def simple_registry_release?(candidate)
          releases = Array(latest_version_finder.package_details&.releases).select do |release|
            release.version == candidate
          end
          releases.any? && releases.all? { |release| release.details.key?("simple_registry") }
        end

        sig { params(requirement: String, version: Dependabot::Version).returns(T::Boolean) }
        def accepts_version?(requirement, version)
          Python::Requirement.new(requirement).satisfied_by?(version)
        rescue Gem::Requirement::BadRequirementError
          true
        end

        sig { returns(T::Array[Pin]) }
        def constraints_pins
          constraint_pins_for_paths(scoped_constraints_paths)
        end

        sig { params(paths: T::Array[String]).returns(T::Array[Pin]) }
        def constraint_pins_for_paths(paths)
          dependency_files.flat_map do |file|
            path = normalize_path(file.name)
            next [] unless paths.include?(path)

            file.content.to_s.gsub(/\\\r?\n/, "").lines.filter_map do |line|
              parse_pin(line.sub(/\s+#.*|\s+--hash[=\s].*/, "").strip)
            end
          end.uniq
        end

        sig { returns(T::Array[String]) }
        def scoped_constraints_paths
          requirements = requirement_files_for_dependency
          named_constraints = requirements.select { |path| File.basename(path).start_with?("constraints") }
          pyproject_constraints = relevant_pyproject_files_for_dependency.flat_map do |file|
            constraints_for_pyproject(file)
          end
          manifest_constraints = constraint_scopes_for_requirement_files(requirements).flat_map { |_, paths, _| paths }
          named_constraints + pyproject_constraints + manifest_constraints
        end

        sig { params(requirement_files: T::Array[String]).returns(T::Array[ConstraintScope]) }
        def constraint_scopes_for_requirement_files(requirement_files)
          target_paths = requirement_files.map { |path| normalize_path(path) }
          manifest_scopes = requirement_constraint_declaration_files.filter_map do |file|
            constraint_scope_for_file(file, target_paths)
          end
          pyproject_scopes = pyproject_files.filter_map do |file|
            pyproject_constraint_scope_for_file(file, target_paths)
          end
          scopes = manifest_scopes + pyproject_scopes
          return scopes.uniq unless scopes.empty?

          direct_constraint_scopes(target_paths)
        end

        sig do
          params(file: Dependabot::DependencyFile, target_paths: T::Array[String])
            .returns(T.nilable(ConstraintScope))
        end
        def constraint_scope_for_file(file, target_paths)
          constraint_paths = requirement_constraints_from_file(file)
          return if constraint_paths.empty?

          file_path = normalize_path(file.name)
          files = ([file_path] + constraint_paths).uniq
          return unless files.intersect?(target_paths)

          pin_paths = constraint_paths
          pin_paths = [file_path] + pin_paths if File.basename(file_path).start_with?("constraints")
          [files, pin_paths.uniq, nil]
        end

        sig do
          params(pyproject: Dependabot::DependencyFile, target_paths: T::Array[String])
            .returns(T.nilable(ConstraintScope))
        end
        def pyproject_constraint_scope_for_file(pyproject, target_paths)
          declared_paths = constraints_for_pyproject(pyproject)
          return if declared_paths.empty?

          constraint_paths = declared_paths.flat_map { |path| constraint_file_graph_paths(path) }.uniq
          pyproject_path = normalize_path(pyproject.name)
          matching_requirement_paths = target_paths.select do |path|
            pyproject_matches_requirement_files?(pyproject: pyproject, requirement_files: [path])
          end
          files = ([pyproject_path] + matching_requirement_paths + constraint_paths).uniq
          return unless files.intersect?(target_paths)

          pin_paths = constraint_paths.reject { |path| url_path?(path) }
          [files, pin_paths, pyproject_path]
        end

        sig { params(path: String).returns(T::Array[String]) }
        def constraint_file_graph_paths(path)
          normalized_path = normalize_path(path)
          return [normalized_path] if url_path?(normalized_path)

          file = dependency_files.find { |candidate| normalize_path(candidate.name) == normalized_path }
          [normalized_path] + (file ? requirement_constraints_from_file(file) : [])
        end

        sig { params(target_paths: T::Array[String]).returns(T::Array[ConstraintScope]) }
        def direct_constraint_scopes(target_paths)
          target_paths.filter_map do |path|
            next unless File.basename(path).start_with?("constraints") || constraints_files.include?(path)

            [[path], [path], nil]
          end
        end

        sig { params(entry: String).returns(T.nilable(Pin)) }
        def parse_pin(entry)
          package_requirement, marker = split_requirement_and_marker(entry)
          return unless package_requirement && constraint_pin_marker_satisfied?(marker)

          parsed = parse_requirement(package_requirement)
          return unless parsed

          name, requirement = parsed
          version = exact_version(requirement)
          [name, version] if version
        end

        sig { params(marker: T.nilable(String)).returns(T::Boolean) }
        def constraint_pin_marker_satisfied?(marker)
          return true unless marker&.match?(/\bpython(?:_full)?_version\b/)

          constraint_pin_marker_evaluator.marker_satisfied?(
            marker: marker,
            python_version: language_version_manager.python_version
          )
        end

        sig { params(requirement: String).returns(T.nilable(String)) }
        def exact_version(requirement)
          requirement.split(",").filter_map { |part| part.strip[EXACT_PIN, 1] }
                     .find { |version| Python::Version.correct?(version) }
        end

        sig { returns(T::Boolean) }
        def pyproject_scope_ambiguous_for_constraints?
          pyproject_scope_ambiguous_for_requirement_files?(requirement_files_for_dependency)
        end

        sig { params(requirement_files: T::Array[String]).returns(T::Boolean) }
        def pyproject_scope_ambiguous_for_requirement_files?(requirement_files)
          pyproject_files.length > 1 && relevant_pyproject_files_for_requirement_files(requirement_files).empty?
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

        sig do
          params(
            updated_files: T::Array[Dependabot::DependencyFile],
            requirement_files: T::Array[String],
            pyproject_path: T.nilable(String)
          ).returns(T::Array[Pin])
        end
        def pinned_pyproject_dependencies(updated_files:, requirement_files:, pyproject_path:)
          projects = if pyproject_path
                       pyproject_files.select { |file| normalize_path(file.name) == pyproject_path }
                     else
                       relevant_pyproject_files_for_requirement_files(requirement_files)
                     end
          projects.flat_map do |original|
            updated = updated_files.find { |file| file.path == original.path }
            document = if updated
                         FileParser::PyprojectDocument.from_content(T.must(updated.content))
                       else
                         pyproject_document_for(original)
                       end
            document.pip_dependency_entries.filter_map { |entry| parse_pin(entry) }
          end.uniq
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def relevant_pyproject_files_for_dependency
          relevant_pyproject_files_for_requirement_files(requirement_files_for_dependency)
        end

        sig { params(requirement_files: T::Array[String]).returns(T::Array[Dependabot::DependencyFile]) }
        def relevant_pyproject_files_for_requirement_files(requirement_files)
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

        sig { params(dependency: Dependabot::Dependency).returns(T::Array[String]) }
        def dependency_requirement_files(dependency)
          dependency.requirements.filter_map do |requirement|
            path = requirement.file
            normalize_path(path) if path
          end.uniq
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

        sig { params(name: String, version: String).returns([T::Array[String], Symbol]) }
        def pin_metadata(name, version)
          key = [registry_json_urls, name, version]
          @pin_metadata_cache[key] ||= fetch_pin_metadata(name, version)
        end

        sig { params(name: String, version: String).returns([T::Array[String], Symbol]) }
        def fetch_pin_metadata(name, version)
          response, status = dependency_metadata_response(name: name, version: version)
          [response ? (requires_dist_from_response(response) || []) : [], status]
        rescue JSON::ParserError
          Dependabot.logger.warn("Failed to parse python dependency metadata JSON response for #{name}@#{version}")
          [[], :unavailable]
        end

        sig { params(name: String, version: String).returns([T.nilable(Excon::Response), Symbol]) }
        def dependency_metadata_response(name:, version:)
          had_transport_error = T.let(false, T::Boolean)
          saw_not_found = T.let(false, T::Boolean)

          registry_json_urls.each do |registry_url|
            url = "#{registry_url}#{name}/#{version}/json/"
            response = Dependabot::RegistryClient.get(url: url)
            return [response, :found] if response.status == 200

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

          [nil, saw_not_found && !had_transport_error ? :not_found : :unavailable]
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
          dependency_files.select do |file|
            requirements_manifest_file?(file) || requirement_constraints_from_file(file).any?
          end
        end

        sig { params(file: Dependabot::DependencyFile).returns(T::Boolean) }
        def requirements_manifest_file?(file)
          basename = File.basename(normalize_path(file.name))
          return true if basename.start_with?("requirements")

          false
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
          requirement_constraints_from_file_with_visited_paths(file, [])
        end

        sig do
          params(file: Dependabot::DependencyFile, visited_paths: T::Array[String]).returns(T::Array[String])
        end
        def requirement_constraints_from_file_with_visited_paths(file, visited_paths)
          file_path = normalize_path(file.name)
          return [] if visited_paths.include?(file_path)

          content = file.content
          return [] unless content

          paths = content.each_line.filter_map do |line|
            path = constraint_path_from_line(line)
            next unless path

            resolve_constraint_path(path: path.strip, declaring_file: file)
          end
          nested_paths = paths.flat_map do |path|
            next [] if url_path?(path)

            included_file = dependency_files.find { |candidate| normalize_path(candidate.name) == path }
            next [] unless included_file

            requirement_constraints_from_file_with_visited_paths(included_file, visited_paths + [file_path])
          end
          paths + nested_paths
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

        sig { params(requirement_string: String).returns(T.nilable(Pin)) }
        def parse_requirement(requirement_string)
          package_requirement, marker = split_requirement_and_marker(requirement_string)
          return nil unless marker_satisfied_for_python?(marker)
          return nil if package_requirement.nil?

          match = package_requirement.match(PACKAGE_SPECIFIER)
          return nil unless match

          [NameNormaliser.normalise(T.must(match[1])), (match[2] || match[3]).to_s.strip]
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
