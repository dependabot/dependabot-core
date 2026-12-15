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
require "dependabot/python/requirement_parser"
require "dependabot/python/package/distribution_requirements"
require "dependabot/python/package/package_registry_finder"
require "dependabot/python/pip_compile_file_matcher"
require "dependabot/python/update_checker"
require "dependabot/python/update_checker/latest_version_finder"
require "dependabot/python/file_parser/python_requirement_parser"
require "dependabot/python/file_parser/pyproject_document"
require "dependabot/python/file_parser/setup_file_parser"
require "dependabot/python/marker_evaluator"

module Dependabot
  module Python
    class UpdateChecker
      # This resolver intentionally co-locates resolution, marker handling, and
      # constraints matching to keep compatibility decisions in one place.
      # rubocop:disable-next Metrics/ClassLength
      class PipVersionResolver
        extend T::Sig

        class ConstraintsPin < T::Struct
          const :name, String
          const :version, String
          const :file, String
        end

        class CoupledUpdate < T::Struct
          const :version, Dependabot::Version
          const :peers, T::Array[Dependabot::Dependency]
        end

        PLATFORM_MARKER = /\b(?:os_name|sys_platform|platform_\w+|implementation_(?:name|version))\b/
        REQUIREMENT_NAME_WITH_EXTRAS = /\A#{RequirementParser::NAME_WITH_EXTRAS}/
        EXACT_SPECIFIER = /\A===?\s*(?<version>#{Python::Version::VERSION_PATTERN})\z/
        MetadataCache = T.type_alias { T::Hash[[String, String, String, String], T.nilable(T::Array[String])] }
        MAX_OPTIONAL_METADATA_FAILURES = 3

        sig do
          params(
            dependency: Dependabot::Dependency,
            dependency_files: T::Array[Dependabot::DependencyFile],
            credentials: T::Array[Dependabot::Credential],
            ignored_versions: T::Array[String],
            security_advisories: T::Array[Dependabot::SecurityAdvisory],
            update_cooldown: T.nilable(Dependabot::Package::ReleaseCooldownOptions),
            raise_on_ignored: T::Boolean,
            peer_ignored_versions: T.nilable(T.proc.params(peer: Dependabot::Dependency).returns(T::Array[String])),
            metadata_cache: T.nilable(MetadataCache),
            metadata_failures: T.nilable(T::Hash[String, Integer])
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
          peer_ignored_versions: nil,
          metadata_cache: nil,
          metadata_failures: nil
        )
          @dependency = dependency
          @dependency_files = dependency_files
          @credentials = credentials
          @ignored_versions = ignored_versions
          @security_advisories = security_advisories
          @update_cooldown = update_cooldown
          @raise_on_ignored = raise_on_ignored
          @peer_ignored_versions = peer_ignored_versions
          @latest_version_finder = T.let(nil, T.nilable(LatestVersionFinder))
          @python_requirement_parser = T.let(nil, T.nilable(FileParser::PythonRequirementParser))
          @language_version_manager = T.let(nil, T.nilable(LanguageVersionManager))
          @marker_evaluator = T.let(nil, T.nilable(Dependabot::Python::MarkerEvaluator))
          @registry_urls = T.let(nil, T.nilable(T::Array[String]))
          @requires_dist_cache = T.let(metadata_cache || {}, MetadataCache)
          @metadata_failures = T.let(metadata_failures || {}, T::Hash[String, Integer])
          @constraints_pins = T.let(nil, T.nilable(T::Array[ConstraintsPin]))
          @constraints_files = T.let(nil, T.nilable(T::Array[String]))
          @constraints_file_basenames = T.let(nil, T.nilable(T::Array[String]))
          @requirement_file_directories = T.let(nil, T.nilable(T::Array[String]))
          @pyproject_document_cache = T.let({}, T::Hash[String, FileParser::PyprojectDocument])
        end

        sig { returns(T.nilable(Dependabot::Version)) }
        def latest_resolvable_version
          candidate = latest_version_finder.latest_version(language_version: language_version_manager.python_version)
          return candidate if candidate.nil?
          return candidate if compatible_with_pins?(candidate)

          nil
        end

        # When the target release requires other exact pins from the same constraints file
        # (e.g. pydantic requires pydantic-core==x), returns the pins that must move with it.
        sig { params(parsed_dependencies: T::Array[Dependabot::Dependency]).returns(T.nilable(CoupledUpdate)) }
        def coupled_update(parsed_dependencies)
          candidate = coupled_candidate
          return nil unless candidate && compatible_with_pinned_pyproject_dependencies?(candidate)

          extras = activated_pin_extras(unchanged_pin_metadata([normalised_dependency_name]))
          conflicts = candidate_pin_conflicts(candidate, activated_extras: extras[normalised_dependency_name])
          return nil if conflicts.nil? || conflicts.empty?

          peers = conflicts.filter_map do |pin, requirements|
            installed = parsed_dependencies.find { |dep| dep.name == pin.name }
            coupled_peer(pin, requirements, installed) if installed
          end
          return nil unless peers.length == conflicts.length && safe_coupled_pins?(candidate, peers)

          CoupledUpdate.new(version: candidate, peers: peers)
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
          return candidate if candidate.nil?
          return candidate if compatible_with_pins?(candidate)

          nil
        end

        private

        sig { returns(T.nilable(Dependabot::Version)) }
        def coupled_candidate
          return if constraints_pins.empty?
          return unless constraints_pins.map(&:name).uniq.length == constraints_pins.length

          python_version = language_version_manager.python_version
          installed = dependency.numeric_version
          if installed && security_advisories.any? { |advisory| advisory.vulnerable?(installed) }
            latest_version_finder.lowest_security_fix_version(language_version: python_version)
          else
            latest_version_finder.latest_version(language_version: python_version)
          end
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

        sig { params(candidate: Dependabot::Version, target: String).returns(T::Boolean) }
        def compatible_with_pinned_pyproject_dependencies?(candidate, target: dependency.name)
          return true unless constraints_dependency?

          pinned_dependencies = pinned_pyproject_dependencies
          return false if pinned_dependencies.none? && pyproject_scope_ambiguous_for_constraints?
          return true if pinned_dependencies.none?

          pinned_dependencies.all? do |name, version|
            pin_allows?(name: name, version: version, candidate: candidate, target: target)
          end
        end

        sig { params(candidate: Dependabot::Version).returns(T::Boolean) }
        def compatible_with_pins?(candidate)
          return false unless compatible_with_pinned_pyproject_dependencies?(candidate)
          return true unless dependency.package_manager == "pip"
          return true if constraints_pins.empty?

          name = normalised_dependency_name
          metadata = unchanged_pin_metadata([name])
          extras = activated_pin_extras(metadata)
          unchanged_pins_allow?({ name => candidate }, metadata, extras) &&
            candidate_pin_conflicts(candidate, activated_extras: extras[name])&.empty? == true &&
            validates_pinned_extras?(name, candidate, extras)
        end

        sig { params(updated_names: T::Array[String]).returns(T::Hash[ConstraintsPin, T::Array[String]]) }
        def unchanged_pin_metadata(updated_names)
          unchanged = constraints_pins.reject { |pin| updated_names.include?(pin.name) }
          unchanged.to_h { |pin| [pin, requires_dist_for(name: pin.name, version: pin.version) || []] }
        end

        sig do
          params(
            updates: T::Hash[String, Dependabot::Version],
            metadata: T::Hash[ConstraintsPin, T::Array[String]],
            extras: T::Hash[String, T::Array[String]]
          ).returns(T::Boolean)
        end
        def unchanged_pins_allow?(updates, metadata, extras)
          metadata.all? do |pin, requires_dist|
            updates.all? do |name, version|
              requirements = requirements_on(
                source: pin.name, target: name, requires_dist: requires_dist, activated_extras: extras[pin.name]
              )
              requirements_satisfied?(requirements, version)
            end
          end
        end

        sig { params(metadata: T::Hash[ConstraintsPin, T::Array[String]]).returns(T::Hash[String, T::Array[String]]) }
        def activated_pin_extras(metadata)
          extras = T.let({}, T::Hash[String, T::Array[String]])
          edges = metadata.flat_map do |pin, requirements|
            requirements.filter_map { |entry| pinned_extra_edge(pin.name, entry) }
          end
          loop do
            changed = T.let(false, T::Boolean)
            edges.each do |source, target, marker, names|
              next unless marker_applies_to_release?(marker, source, extras[source])

              current = extras.fetch(target, [])
              expanded = current | names
              next if expanded == current

              extras[target] = expanded
              changed = true
            end
            break unless changed
          end
          extras
        end

        sig { params(source: String, entry: String).returns(T.nilable([String, String, T.nilable(String), T::Array[String]])) }
        def pinned_extra_edge(source, entry)
          requirement, marker = split_requirement_and_marker(entry)
          match = requirement&.match(REQUIREMENT_NAME_WITH_EXTRAS)
          return unless match && match[:extras]

          target = NameNormaliser.normalise(T.must(match[:name]))
          return unless constraints_pins.any? { |pin| pin.name == target }

          [source, target, marker, extra_names(T.must(match[:extras]))]
        end

        # Finds pins that the candidate itself requires at a different version.
        sig do
          params(
            candidate: Dependabot::Version,
            name: String,
            updates: T::Hash[String, Dependabot::Version],
            activated_extras: T.nilable(T::Array[String])
          ).returns(T.nilable(T::Array[[ConstraintsPin, T::Array[String]]]))
        end
        def candidate_pin_conflicts(candidate, name: normalised_dependency_name, updates: {}, activated_extras: nil)
          peers = constraints_pins.reject { |pin| pin.name == name }
          return [] if peers.empty?

          requires_dist = requires_dist_for(name: name, version: candidate.to_s, required: true)
          return nil if requires_dist.nil?

          peers.filter_map do |pin|
            requirements = requirements_on(
              source: name, target: pin.name, requires_dist: requires_dist, activated_extras: activated_extras
            )
            next if requirements_satisfied?(requirements, updates[pin.name] || Python::Version.new(pin.version))

            [pin, requirements]
          end
        end

        sig do
          params(
            pin: ConstraintsPin,
            requirements: T::Array[String],
            installed: Dependabot::Dependency
          ).returns(T.nilable(Dependabot::Dependency))
        end
        def coupled_peer(pin, requirements, installed)
          previous_requirement = companion_requirement(pin, installed)
          return nil unless previous_requirement

          specifiers = requirements.flat_map { |req| req.split(",").map(&:strip) }
          return nil unless specifiers.any? { |req| req.match?(EXACT_SPECIFIER) }

          new_version = eligible_companion_version(installed, specifiers.join(","))
          return nil unless new_version && acceptable_companion?(installed, previous_requirement, new_version)

          Dependabot::Dependency.new(
            name: pin.name,
            version: new_version.to_s,
            previous_version: installed.version,
            requirements: installed.requirements.map do |requirement|
              next requirement unless requirement == previous_requirement

              Dependabot::DependencyRequirement.create(requirement.merge(requirement: "==#{new_version}"))
            end,
            previous_requirements: installed.requirements,
            package_manager: installed.package_manager,
            metadata: installed.metadata.merge(coupled_pin_companion: true)
          )
        end

        sig do
          params(pin: ConstraintsPin, installed: Dependabot::Dependency)
            .returns(T.nilable(Dependabot::DependencyRequirement))
        end
        def companion_requirement(pin, installed)
          return unless installed.version == pin.version

          installed.requirements.find { |req| req.file == pin.file && req.requirement_string == "==#{pin.version}" }
        end

        sig do
          params(
            installed: Dependabot::Dependency,
            previous_requirement: Dependabot::DependencyRequirement,
            version: Dependabot::Version
          ).returns(T::Boolean)
        end
        def acceptable_companion?(installed, previous_requirement, version)
          version > Python::Version.new(installed.version) &&
            companion_requirements_allow?(installed, previous_requirement, version)
        end

        sig do
          params(peer: Dependabot::Dependency, pin: Dependabot::DependencyRequirement, version: Dependabot::Version)
            .returns(T::Boolean)
        end
        def companion_requirements_allow?(peer, pin, version)
          peer.requirements.all? do |requirement|
            next true if requirement == pin

            requirement.source.nil? && Python::Requirement.new(requirement.requirement_string).satisfied_by?(version)
          end
        rescue Gem::Requirement::BadRequirementError
          false
        end

        sig { params(peer: Dependabot::Dependency, specifiers: String).returns(T.nilable(Dependabot::Version)) }
        def eligible_companion_version(peer, specifiers)
          requirement = Python::Requirement.new(specifiers)
          finder = LatestVersionFinder.new(
            dependency: peer,
            dependency_files: dependency_files,
            credentials: credentials,
            ignored_versions: peer_ignored_versions(peer),
            cooldown_options: @update_cooldown,
            security_advisories: []
          )
          eligible = finder.eligible_releases(language_version: language_version_manager.python_version)
          match = eligible&.find { |release| requirement.satisfied_by?(release.version) }
          return match.version if match

          Dependabot.logger.warn("Skipping #{peer.name} in coupled update: no eligible release for #{specifiers}")
          nil
        rescue Gem::Requirement::BadRequirementError
          nil
        rescue Excon::Error, Dependabot::DependencyFileNotResolvable
          Dependabot.logger.warn("Skipping #{peer.name} in coupled update: release metadata unavailable")
          nil
        end

        sig { params(candidate: Dependabot::Version, peers: T::Array[Dependabot::Dependency]).returns(T::Boolean) }
        def safe_coupled_pins?(candidate, peers)
          updates = T.let({ normalised_dependency_name => candidate }, T::Hash[String, Dependabot::Version])
          peers.each { |peer| updates[peer.name] = Python::Version.new(peer.version) }
          return false if compiled_output_pins?(updates.keys)

          external = external_pins(updates.keys)
          metadata = unchanged_pin_metadata(updates.keys).merge(
            external.to_h { |pin| [pin, requires_dist_for(name: pin.name, version: pin.version) || []] }
          )
          extras = activated_pin_extras(metadata)
          return false unless unchanged_pins_allow?(updates, metadata, extras)

          updates.all? { |name, version| coupled_version_allowed?(name, version, updates, extras, external) }
        end

        sig do
          params(
            name: String,
            version: Dependabot::Version,
            updates: T::Hash[String, Dependabot::Version],
            extras: T::Hash[String, T::Array[String]],
            external: T::Array[ConstraintsPin]
          ).returns(T::Boolean)
        end
        def coupled_version_allowed?(name, version, updates, extras, external)
          compatible_with_pinned_pyproject_dependencies?(version, target: name) &&
            validates_pinned_extras?(name, version, extras) &&
            candidate_pin_conflicts(
              version, name: name, updates: updates, activated_extras: extras[name]
            )&.empty? == true &&
            external_pins_allow?(name, version, external, extras[name])
        end

        # Exact pins outside the constraints files are installed alongside the coupled pins.
        sig { params(updated_names: T::Array[String]).returns(T::Array[ConstraintsPin]) }
        def external_pins(updated_names)
          checked_files = constraints_pins.map { |pin| normalize_path(pin.file) }
          manifest_pins = dependency_files.flat_map do |file|
            next [] unless requirements_manifest_file?(file) && !checked_files.include?(normalize_path(file.name))

            pins_in(file)
          end
          pyproject_pins = pinned_pyproject_dependencies.map do |name, version|
            ConstraintsPin.new(name: name, version: version, file: "pyproject.toml")
          end
          pins = (manifest_pins + pyproject_pins + setup_pins).select do |pin|
            !updated_names.include?(pin.name) && Python::Version.correct?(pin.version)
          end
          pins.uniq { |pin| [pin.name, pin.version] }
        end

        sig do
          params(
            name: String,
            version: Dependabot::Version,
            pins: T::Array[ConstraintsPin],
            activated_extras: T.nilable(T::Array[String])
          ).returns(T::Boolean)
        end
        def external_pins_allow?(name, version, pins, activated_extras)
          return true if pins.empty?

          requires_dist = requires_dist_for(name: name, version: version.to_s, required: true)
          return false unless requires_dist

          pins.all? do |pin|
            requirements = requirements_on(
              source: name, target: pin.name, requires_dist: requires_dist, activated_extras: activated_extras
            )
            requirements_satisfied?(requirements, Python::Version.new(pin.version))
          end
        end

        sig do
          params(name: String, version: Dependabot::Version, extras: T::Hash[String, T::Array[String]])
            .returns(T::Boolean)
        end
        def validates_pinned_extras?(name, version, extras)
          pinned_names = constraints_pins.map(&:name)
          return true if pinned_names.none? { |pin| pin != name }

          requirements = requires_dist_for(name: name, version: version.to_s, required: true)
          return false unless requirements

          requirements.none? do |entry|
            target = target_with_unvalidated_extras(entry, name, extras)
            next false unless target

            Dependabot.logger.warn("Skipping update for #{name}: it activates unvalidated extras on #{target}")
            true
          end
        end

        sig do
          params(entry: String, source: String, extras: T::Hash[String, T::Array[String]])
            .returns(T.nilable(String))
        end
        def target_with_unvalidated_extras(entry, source, extras)
          edge = pinned_extra_edge(source, entry)
          return unless edge

          _, target, marker, names = edge
          return unless marker_applies_to_release?(marker, source, extras[source])

          target unless (names - selected_extras_for(target) - extras.fetch(target, [])).empty?
        end

        sig { params(names: T::Array[String]).returns(T::Boolean) }
        def compiled_output_pins?(names)
          matcher = PipCompileFileMatcher.new(dependency_files.select { |file| file.name.end_with?(".in") })
          dependency_files.any? do |file|
            matcher.lockfile_for_pip_compile_file?(file) && pins_in(file).any? { |pin| names.include?(pin.name) }
          end
        end

        sig { params(peer: Dependabot::Dependency).returns(T::Array[String]) }
        def peer_ignored_versions(peer)
          provider = @peer_ignored_versions
          provider ? provider.call(peer) : []
        end

        sig do
          params(name: String, version: String, candidate: Dependabot::Version, target: String).returns(T::Boolean)
        end
        def pin_allows?(name:, version:, candidate:, target: dependency.name)
          requires_dist = requires_dist_for(name: name, version: version)
          return true if requires_dist.nil?

          requirements = requirements_on(source: name, target: target, requires_dist: requires_dist)
          requirements_satisfied?(requirements, candidate)
        end

        sig { params(requirements: T::Array[String], version: Dependabot::Version).returns(T::Boolean) }
        def requirements_satisfied?(requirements, version)
          requirements.all? do |requirement|
            Python::Requirement.new(requirement).satisfied_by?(version)
          rescue Gem::Requirement::BadRequirementError
            # If one metadata requirement is unsupported, ignore it but still
            # enforce any other valid constraints for this dependency.
            true
          end
        end

        sig { returns(T::Array[ConstraintsPin]) }
        def constraints_pins
          @constraints_pins ||= dependency.requirements.filter_map(&:file).uniq.flat_map do |raw_file|
            next [] unless constraints_file?(raw_file, normalize_path(raw_file))

            file = dependency_files.find { |f| normalize_path(f.name) == normalize_path(raw_file) }
            file ? pins_in(file) : []
          end
        end

        sig { params(file: Dependabot::DependencyFile).returns(T::Array[ConstraintsPin]) }
        def pins_in(file)
          logical_requirement_lines(file).filter_map do |line|
            name, version = parse_constraints_pin(line)
            ConstraintsPin.new(name: name, version: version, file: file.name) if name && version
          end
        end

        sig { params(line: String).returns(T.nilable([String, String])) }
        def parse_constraints_pin(line)
          without_hashes = line.gsub(/\s+--hash(?:=|\s+)\S+/, "")
          requirement_string, marker = split_requirement_and_marker(without_hashes.sub(/\s#.*/, "").strip)
          return nil unless requirement_string && pin_marker_applies?(marker)

          match = requirement_string.match(RequirementParser::VALID_REQ_TXT_REQUIREMENT)
          return nil unless match

          version = match[:requirements].to_s.split(",").filter_map do |specifier|
            specifier.strip.match(EXACT_SPECIFIER)&.[](:version)
          end.first
          return nil unless version

          [NameNormaliser.normalise(T.must(match[:name])), version]
        end

        sig { params(marker: T.nilable(String)).returns(T::Boolean) }
        def pin_marker_applies?(marker)
          return true if marker.nil? || marker.empty?

          evaluator = @pin_marker_evaluator ||= T.let(
            Dependabot::Python::MarkerEvaluator.new(non_python_markers_satisfied: true),
            T.nilable(Dependabot::Python::MarkerEvaluator)
          )
          evaluator.marker_satisfied?(marker: marker, python_version: language_version_manager.python_version)
        end

        sig { returns(String) }
        def normalised_dependency_name
          NameNormaliser.normalise(dependency.name)
        end

        sig { returns(T::Boolean) }
        def pyproject_scope_ambiguous_for_constraints?
          pyproject_files.length > 1 && relevant_pyproject_files_for_dependency.empty?
        end

        sig { returns(T::Boolean) }
        def constraints_dependency?
          normalized_requirement_files.any? do |raw_file, normalized_file|
            constraints_file?(raw_file, normalized_file)
          end
        end

        sig { params(raw_file: String, normalized_file: String).returns(T::Boolean) }
        def constraints_file?(raw_file, normalized_file)
          constraints_files.include?(normalized_file) ||
            (File.dirname(raw_file) == "." && constraints_file_basenames.include?(File.basename(normalized_file))) ||
            File.basename(normalized_file).start_with?("constraints")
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
          pyproject_document_for(pyproject).pip_dependency_entries.filter_map do |entry|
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

        # A failed lookup is distinct from a release with no requirements.
        sig { params(name: String, version: String, required: T::Boolean).returns(T.nilable(T::Array[String])) }
        def requires_dist_for(name:, version:, required: false)
          name = NameNormaliser.normalise(name)
          registry_urls.each do |url|
            key = [url, language_version_manager.python_version, name, version]
            unless @requires_dist_cache.key?(key)
              next if !required && @metadata_failures.fetch(url, 0) >= MAX_OPTIONAL_METADATA_FAILURES

              @requires_dist_cache[key] = fetch_registry_requirements(registry_url: url, name: name, version: version)
              if @requires_dist_cache[key]
                @metadata_failures[url] = 0 if @metadata_failures.key?(url)
              else
                Dependabot.logger.warn(
                  "Skipping #{name}==#{version} in compatibility check for #{dependency.name}: metadata unavailable"
                )
              end
            end
            requirements = @requires_dist_cache[key]
            return requirements if requirements
          end
          nil
        end

        sig { params(registry_url: String, name: String, version: String).returns(T.nilable(T::Array[String])) }
        def fetch_registry_requirements(registry_url:, name:, version:)
          json_url = registry_url.sub(%r{/simple/?$}i, "/pypi/")
          response = Package::DistributionRequirements.get("#{json_url}#{name}/#{version}/json/")
          return requires_dist_from_response(response) if response.status == 200

          if response.status == 404
            return if Package::MAIN_PYPI_INDEXES.include?(registry_url)

            return Package::DistributionRequirements.fetch(
              index_url: registry_url,
              name: name,
              version: version,
              python_version: language_version_manager.python_version
            )
          end

          Dependabot.logger.warn(
            "Unexpected python dependency metadata response #{response.status} for #{name}@#{version}"
          )
          nil
        rescue JSON::ParserError, Dependabot::DependencyFileNotResolvable
          Dependabot.logger.warn("Failed to parse python dependency metadata JSON response")
          nil
        rescue Excon::Error
          failures = @metadata_failures[registry_url] = @metadata_failures.fetch(registry_url, 0) + 1
          if failures == MAX_OPTIONAL_METADATA_FAILURES
            Dependabot.logger.warn("Skipping further optional Python pin metadata lookups for an unavailable index")
          end
          Dependabot.logger.warn("Failed to fetch python dependency metadata for #{name}@#{version}")
          nil
        rescue URI::InvalidURIError
          nil
        end

        sig { returns(T::Array[String]) }
        def registry_urls
          @registry_urls ||= Package::PackageRegistryFinder.new(
            dependency_files: dependency_files,
            credentials: credentials,
            dependency: dependency
          ).registry_urls
        end

        sig do
          params(source: String, target: String, requires_dist: T::Array[String], activated_extras: T.nilable(T::Array[String]))
            .returns(T::Array[String])
        end
        def requirements_on(source:, target:, requires_dist:, activated_extras: nil)
          requires_dist.filter_map do |requirement_string|
            parse_target_requirement(requirement_string, target, source, activated_extras)
          end.uniq
        end

        sig { returns(T::Hash[String, T::Array[String]]) }
        def requested_extras
          @requested_extras ||= T.let(
            dependency_files.each_with_object(T.let({}, T::Hash[String, T::Array[String]])) do |file, extras|
              manifest_requirement_entries(file).each do |entry|
                requirement, marker = split_requirement_and_marker(entry)
                next unless pin_marker_applies?(marker)

                match = requirement&.match(REQUIREMENT_NAME_WITH_EXTRAS)
                next unless match && match[:extras]

                name = NameNormaliser.normalise(T.must(match[:name]))
                (extras[name] ||= []).concat(extra_names(T.must(match[:extras])))
              end
            end,
            T.nilable(T::Hash[String, T::Array[String]])
          )
        end

        sig { params(file: Dependabot::DependencyFile).returns(T::Array[String]) }
        def manifest_requirement_entries(file)
          return pyproject_document_for(file).pip_dependency_entries if File.basename(file.name) == "pyproject.toml"
          return logical_requirement_lines(file) if requirements_manifest_file?(file)

          []
        end

        sig { params(file: Dependabot::DependencyFile).returns(T::Array[String]) }
        def logical_requirement_lines(file)
          file.content.to_s.gsub(/\\\s*\n\s*/, " ").lines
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
          file.name.end_with?(".txt", ".in")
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
          body = T.cast(JSON.parse(response.body), Object)
          return nil unless body.is_a?(Hash)

          info_obj = T.cast(body["info"], T.nilable(Object))
          return nil unless info_obj.is_a?(Hash) && info_obj.key?("requires_dist")

          requires_dist_obj = T.cast(info_obj["requires_dist"], T.nilable(Object))
          return [] if requires_dist_obj.nil?
          return nil unless requires_dist_obj.is_a?(Array)

          requires_dist_obj.filter_map do |entry|
            entry_obj = T.cast(entry, T.nilable(Object))
            entry_obj if entry_obj.is_a?(String)
          end
        end

        sig do
          params(requirement_string: String, target: String, source: String, activated_extras: T.nilable(T::Array[String]))
            .returns(T.nilable(String))
        end
        def parse_target_requirement(requirement_string, target, source, activated_extras)
          package_requirement, marker = split_requirement_and_marker(requirement_string)
          return nil if package_requirement.nil?

          match = package_requirement.match(
            /\A(?<name>[A-Za-z0-9][A-Za-z0-9._\-]*)(?:\[[^\]]+\])?\s*
              (?:\((?<requirement>[^)]*)\)|(?<bare>[<>=!~].*))?\z/x
          )
          return nil unless match
          return nil unless NameNormaliser.normalise(T.must(match[:name])) == NameNormaliser.normalise(target)
          return nil unless marker_applies_to_release?(marker, source, activated_extras)

          (match[:requirement] || match[:bare])&.strip
        end

        sig do
          params(marker: T.nilable(String), source: String, activated_extras: T.nilable(T::Array[String]))
            .returns(T::Boolean)
        end
        def marker_applies_to_release?(marker, source, activated_extras = nil)
          return marker_satisfied_for_python?(marker) unless marker&.match?(/\bextra\b/)

          extras = selected_extras_for(source) | (activated_extras || [])
          evaluator = if marker.match?(PLATFORM_MARKER)
                        MarkerEvaluator.new(non_python_markers_satisfied: true)
                      else
                        marker_evaluator
                      end
          ["", *extras].uniq.any? do |extra|
            evaluator.marker_satisfied?(
              marker: marker,
              python_version: language_version_manager.python_version,
              extra: extra
            )
          end
        end

        sig { params(name: String).returns(T::Array[String]) }
        def selected_extras_for(name)
          extras = requested_extras.fetch(name, []) + setup_extras.fetch(name, [])
          return extras unless name == normalised_dependency_name

          extras + extra_names(dependency.metadata_string(:extras).to_s)
        end

        sig { returns(T::Hash[String, T::Array[String]]) }
        def setup_extras
          @setup_extras ||= T.let(
            parse_setup_extras,
            T.nilable(T::Hash[String, T::Array[String]])
          )
        end

        sig { returns(T::Array[[String, T::Array[String], T.nilable(String), T.nilable(String)]]) }
        def setup_declarations
          @setup_declarations ||= T.let(
            if dependency_files.any? { |file| file.name == "setup.py" || file.name == "setup.cfg" }
              FileParser::SetupFileParser.new(dependency_files: dependency_files).declarations
            else
              []
            end,
            T.nilable(T::Array[[String, T::Array[String], T.nilable(String), T.nilable(String)]])
          )
        end

        sig { returns(T::Array[ConstraintsPin]) }
        def setup_pins
          setup_declarations.filter_map do |declaration|
            name, _extras, marker, requirement = declaration
            version = requirement&.match(EXACT_SPECIFIER)&.[](:version)
            ConstraintsPin.new(name: name, version: version, file: "setup.py") if version && pin_marker_applies?(marker)
          end
        end

        sig { returns(T::Hash[String, T::Array[String]]) }
        def parse_setup_extras
          setup_declarations.each_with_object(T.let({}, T::Hash[String, T::Array[String]])) do |declaration, result|
            name, extras, marker = declaration
            next if extras.empty? || !pin_marker_applies?(marker)

            result[name] = result.fetch(name, []) | extras
          end
        end

        sig { params(extras: String).returns(T::Array[String]) }
        def extra_names(extras)
          extras.split(",").map { |extra| NameNormaliser.normalise(extra.strip) }
        end

        sig { params(requirement_string: String).returns([T.nilable(String), T.nilable(String)]) }
        def split_requirement_and_marker(requirement_string)
          marker_evaluator.split_requirement_and_marker(requirement_string)
        end

        sig { params(marker: T.nilable(String)).returns(T::Boolean) }
        def marker_satisfied_for_python?(marker)
          return true if marker.nil? || marker.empty?
          return pin_marker_applies?(marker) if marker.match?(PLATFORM_MARKER)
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
