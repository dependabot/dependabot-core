# typed: strong
# frozen_string_literal: true

require "json"
require "digest"
require "pathname"
require "toml-rb"
require "weakref"
require "sorbet-runtime"
require "excon"
require "dependabot/registry_client"
require "dependabot/python/language_version_manager"
require "dependabot/python/name_normaliser"
require "dependabot/python/package/package_registry_finder"
require "dependabot/python/pip_compile_file_matcher"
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

        OPTIONAL_METADATA_FAILURE_LIMIT = 3

        class OptionalMetadataBudgetExceeded < Dependabot::DependabotError; end
        private_constant :OptionalMetadataBudgetExceeded

        MetadataCache = T.type_alias { T::Hash[String, [Integer, String]] }
        MetadataFailureCache = T.type_alias do
          T::Hash[String, T.any(Excon::Error::Timeout, Excon::Error::Socket)]
        end
        OptionalMetadataFailures = T.type_alias { T::Hash[String, Integer] }
        MetadataCacheScope = T.type_alias { [WeakRef, MetadataCache, MetadataFailureCache, OptionalMetadataFailures] }
        @metadata_caches = T.let({}, T::Hash[Integer, MetadataCacheScope])
        @metadata_cache_mutex = T.let(Mutex.new, Thread::Mutex)

        sig do
          params(
            credentials: T::Array[Dependabot::Credential],
            url: String,
            optional: T::Boolean,
            bypass_registry_error_cache: T::Boolean
          )
            .returns(Excon::Response)
        end
        def self.fetch_metadata(credentials:, url:, optional:, bypass_registry_error_cache: false)
          key = metadata_cache_key(url, credentials)
          @metadata_cache_mutex.synchronize do
            scope = metadata_cache_scope(credentials)
            fetch_metadata_from_scope(
              scope: scope,
              key: key,
              url: url,
              optional: optional,
              bypass_registry_error_cache: bypass_registry_error_cache
            )
          end
        end

        sig do
          params(
            scope: MetadataCacheScope,
            key: String,
            url: String,
            optional: T::Boolean,
            bypass_registry_error_cache: T::Boolean
          ).returns(Excon::Response)
        end
        private_class_method def self.fetch_metadata_from_scope(
          scope:,
          key:,
          url:,
          optional:,
          bypass_registry_error_cache:
        )
          cached = scope[1][key]
          return Excon::Response.new(status: cached[0], body: cached[1]) if cached

          host = URI(url).host
          optional_host = optional ? host : nil
          check_optional_metadata_budget!(scope, optional_host)
          failure_key = metadata_failure_key(url:, host:, optional:, bypass_registry_error_cache:)
          if failure_key && (cached_error = scope[2][failure_key])
            raise cached_error
          end

          begin
            response = fetch_metadata_response(url:, optional:, bypass_registry_error_cache:)
            scope[1][key] = [response.status, response.body] if [200, 404].include?(response.status)
            response
          rescue Excon::Error::Timeout, Excon::Error::Socket => e
            record_metadata_failure(scope, failure_key, optional_host, e)
            raise
          end
        end

        sig do
          params(
            scope: MetadataCacheScope,
            failure_key: T.nilable(String),
            optional_host: T.nilable(String),
            error: T.any(Excon::Error::Timeout, Excon::Error::Socket)
          ).void
        end
        private_class_method def self.record_metadata_failure(scope, failure_key, optional_host, error)
          scope[2][failure_key] = error if failure_key && cacheable_metadata_error?(error)
          return unless optional_host

          scope[3][optional_host] = scope[3].fetch(optional_host, 0) + 1
          check_optional_metadata_budget!(scope, optional_host)
        end

        sig { params(scope: MetadataCacheScope, host: T.nilable(String)).void }
        private_class_method def self.check_optional_metadata_budget!(scope, host)
          return unless host && scope[3].fetch(host, 0) >= OPTIONAL_METADATA_FAILURE_LIMIT

          raise OptionalMetadataBudgetExceeded, "Python peer metadata failure limit reached for #{host}"
        end

        sig do
          params(
            url: String,
            host: T.nilable(String),
            optional: T::Boolean,
            bypass_registry_error_cache: T::Boolean
          )
            .returns(T.nilable(String))
        end
        private_class_method def self.metadata_failure_key(url:, host:, optional:, bypass_registry_error_cache:)
          return unless host
          return "optional:#{url}" if optional
          return "candidate:#{host}" if bypass_registry_error_cache

          nil
        end

        sig { params(url: String, credentials: T::Array[Dependabot::Credential]).returns(String) }
        private_class_method def self.metadata_cache_key(url, credentials)
          credential_scope = credentials.map do |credential|
            [credential.to_h, credential.scope, credential.replaces_base?]
          end
          Digest::SHA256.hexdigest(JSON.generate([url, credential_scope]))
        end

        sig { params(credentials: T::Array[Dependabot::Credential]).returns(MetadataCacheScope) }
        private_class_method def self.metadata_cache_scope(credentials)
          @metadata_caches.delete_if do |_, scope|
            !T.cast(scope[0].weakref_alive?, T.nilable(T::Boolean))
          end
          scope_id = credentials.object_id
          scope = @metadata_caches[scope_id]
          return scope if scope && T.cast(scope[0].__getobj__, T::Array[Dependabot::Credential]).equal?(credentials)

          scope = [WeakRef.new(credentials), {}, {}, {}]
          @metadata_caches[scope_id] = scope
          scope
        end

        sig { params(url: String, optional: T::Boolean, bypass_registry_error_cache: T::Boolean).returns(Excon::Response) }
        private_class_method def self.fetch_metadata_response(url:, optional:, bypass_registry_error_cache:)
          # Optional peer requests must not poison RegistryClient's host-wide error cache or retry timeouts.
          return Excon.get(url, **SharedHelpers.excon_defaults) if optional

          # Candidate metadata is required for compatibility checks, but should not poison release discovery.
          if bypass_registry_error_cache
            return Excon.get(
              url,
              idempotent: true,
              **SharedHelpers.excon_defaults,
              retry_interval: 5
            )
          end

          Dependabot::RegistryClient.get(url: url)
        end

        sig do
          params(error: T.any(Excon::Error::Timeout, Excon::Error::Socket))
            .returns(T::Boolean)
        end
        private_class_method def self.cacheable_metadata_error?(error)
          return true unless error.is_a?(Excon::Error::Socket)

          case error.socket_error
          when EOFError then false
          else true
          end
        end

        sig do
          params(
            dependency: Dependabot::Dependency,
            dependency_files: T::Array[Dependabot::DependencyFile],
            credentials: T::Array[Dependabot::Credential],
            ignored_versions: T::Array[String],
            security_advisories: T::Array[Dependabot::SecurityAdvisory],
            update_cooldown: T.nilable(Dependabot::Package::ReleaseCooldownOptions),
            raise_on_ignored: T::Boolean,
            regenerates_compiled_requirements: T::Boolean,
            dependency_group: T.nilable(Dependabot::DependencyGroup),
            grouped_dependency_ignored_versions: T::Hash[[String, String], T::Array[String]],
            grouped_dependency_security_advisories: T::Hash[[String, String], T::Array[Dependabot::SecurityAdvisory]],
            grouped_dependency_directory: T.nilable(String),
            grouped_dependencies: T.nilable(T::Array[Dependabot::Dependency])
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
          regenerates_compiled_requirements: false,
          dependency_group: nil,
          grouped_dependency_ignored_versions: {},
          grouped_dependency_security_advisories: {},
          grouped_dependency_directory: nil,
          grouped_dependencies: nil
        )
          @dependency = dependency
          @dependency_files = dependency_files
          @credentials = credentials
          @ignored_versions = ignored_versions
          @security_advisories = security_advisories
          @update_cooldown = update_cooldown
          @raise_on_ignored = raise_on_ignored
          @regenerates_compiled_requirements = regenerates_compiled_requirements
          @dependency_group = dependency_group
          @grouped_dependency_ignored_versions = grouped_dependency_ignored_versions
          @grouped_dependency_security_advisories = grouped_dependency_security_advisories
          @grouped_dependency_directory = grouped_dependency_directory
          @grouped_dependencies = T.let(
            grouped_dependencies || dependency_group&.dependencies || [dependency],
            T::Array[Dependabot::Dependency]
          )
          @transitive_requirements_cache = T.let({}, T::Hash[String, T::Array[String]])
          @transitive_requirement_available_cache = T.let({}, T::Hash[String, T::Boolean])
          @pyproject_document_cache = T.let({}, T::Hash[String, FileParser::PyprojectDocument])
          initialize_caches
        end

        sig { returns(T.nilable(Dependabot::Version)) }
        def latest_resolvable_version
          return if constraints_dependency_has_compiled_consumer?

          candidate = latest_version_finder.latest_version(language_version: language_version_manager.python_version)
          return candidate if candidate.nil?
          return candidate if compatible_with_pinned_pyproject_dependencies?(candidate)

          nil
        end

        sig { returns(T.nilable(Dependabot::Version)) }
        def latest_resolvable_version_with_no_unlock
          latest_version_finder
            .latest_version_with_no_unlock(language_version: language_version_manager.python_version)
        end

        sig { returns(T.nilable(Dependabot::Version)) }
        def lowest_resolvable_security_fix_version
          return if constraints_dependency_has_compiled_consumer?

          candidate = latest_version_finder
                      .lowest_security_fix_version(language_version: language_version_manager.python_version)
          return candidate if candidate.nil?
          return candidate if compatible_with_pinned_pyproject_dependencies?(candidate)

          nil
        end

        sig { returns(T.nilable(T::Hash[String, Dependabot::Version])) }
        def resolvable_versions_with_full_unlock
          group = @dependency_group
          return nil unless group && constraints_dependency?
          return nil if constraints_dependency_has_compiled_consumer?

          candidate = full_unlock_candidate
          return nil unless candidate && group_candidate_allowed?(dependency, candidate)

          name = NameNormaliser.normalise(dependency.name)
          versions = T.let({ name => candidate }, T::Hash[String, Dependabot::Version])
          resolvers = T.let({ name => self }, T::Hash[String, PipVersionResolver])
          loop do
            conflicts = conflicting_group_pins(resolvers: resolvers, versions: versions)
            return nil unless conflicts
            return versions if conflicts.empty?

            conflicts.each do |peer_name, peer_version|
              return nil unless add_group_peer?(
                name: peer_name, version: peer_version, versions: versions, resolvers: resolvers
              )
            end
          end
        end

        sig do
          params(
            resolvers: T::Hash[String, PipVersionResolver],
            versions: T::Hash[String, Dependabot::Version]
          ).returns(T.nilable(Dependabot::Version))
        end
        def latest_group_candidate(resolvers:, versions:)
          return nil if constraints_dependency_has_compiled_consumer?

          requirements = resolvers.flat_map do |name, resolver|
            entries = resolver.candidate_metadata_requirements(T.must(versions[name]))
            return nil unless entries

            entries.filter_map { |entry| parse_target_requirement(entry) }
          end

          releases = latest_version_finder.eligible_releases(language_version: language_version_manager.python_version)
          candidate_versions = releases&.map(&:version)
          latest_compatible_group_candidate(candidate_versions, requirements, versions)
        end

        sig { params(candidate: Dependabot::Version).returns(T.nilable(T::Array[String])) }
        def candidate_metadata_requirements(candidate)
          response, metadata_available = dependency_metadata_response(
            name: NameNormaliser.normalise(dependency.name),
            version: candidate.to_s,
            bypass_registry_error_cache: true
          )
          return nil unless metadata_available
          return [] unless response

          requires_dist_from_response(response) || []
        rescue JSON::ParserError
          Dependabot.logger.warn("Failed to parse candidate Python dependency metadata JSON response")
          nil
        end

        protected

        sig { returns(T.nilable(Dependabot::Version)) }
        def latest_candidate_version
          latest_version_finder.latest_version(language_version: language_version_manager.python_version)
        end

        sig do
          params(candidate: Dependabot::Version, updated_versions: T::Hash[String, Dependabot::Version])
            .returns(T.nilable(T::Array[[String, String]]))
        end
        def conflicting_pins(candidate:, updated_versions: {})
          return [] unless constraints_dependency?

          pyproject_pins = pinned_pyproject_dependencies
          return nil if pyproject_pins.none? && pyproject_scope_ambiguous_for_constraints?

          pinned_dependencies = (pyproject_pins + pinned_constraints_file_dependencies).uniq.map do |name, version|
            [name, updated_versions.fetch(name, Python::Version.new(version)).to_s]
          end
          return [] if pinned_dependencies.none?

          conflicts = reverse_conflicting_pins(
            candidate: candidate, pinned_dependencies: pinned_dependencies, required_names: pyproject_pins.map(&:first)
          )
          return nil unless conflicts
          return conflicts if conflicts.any?

          candidate_conflicting_pins(candidate: candidate, pinned_dependencies: pinned_dependencies)
        end

        private

        sig do
          params(
            candidate_versions: T.nilable(T::Array[Dependabot::Version]),
            requirements: T::Array[String],
            versions: T::Hash[String, Dependabot::Version]
          ).returns(T.nilable(Dependabot::Version))
        end
        def latest_compatible_group_candidate(candidate_versions, requirements, versions)
          candidate_versions&.sort&.reverse&.find do |version|
            group_candidate_allowed?(dependency, version) &&
              requirements_allow_version?(requirements, version) &&
              candidate_compatible_with_selected_versions?(version, versions)
          end
        end

        sig { void }
        def initialize_caches
          @latest_version_finder = T.let(nil, T.nilable(LatestVersionFinder))
          @python_requirement_parser = T.let(nil, T.nilable(FileParser::PythonRequirementParser))
          @language_version_manager = T.let(nil, T.nilable(LanguageVersionManager))
          @marker_evaluator = T.let(nil, T.nilable(Dependabot::Python::MarkerEvaluator))
          @registry_json_urls = T.let(nil, T.nilable(T::Array[String]))
          @constraints_files = T.let(nil, T.nilable(T::Array[String]))
          @constraints_file_basenames = T.let(nil, T.nilable(T::Array[String]))
          @requirement_file_directories = T.let(nil, T.nilable(T::Array[String]))
        end

        sig { returns(T.nilable(Dependabot::Version)) }
        def full_unlock_candidate
          installed_version = dependency.version
          vulnerable_installed_version =
            installed_version && security_advisories.any? { |advisory| advisory.affects_version?(installed_version) }
          return latest_candidate_version unless vulnerable_installed_version

          latest_version_finder.lowest_security_fix_version(
            language_version: language_version_manager.python_version
          ) || latest_candidate_version
        end

        sig do
          params(
            resolvers: T::Hash[String, PipVersionResolver],
            versions: T::Hash[String, Dependabot::Version]
          ).returns(T.nilable(T::Array[[String, String]]))
        end
        def conflicting_group_pins(resolvers:, versions:)
          resolvers.flat_map do |name, resolver|
            conflicts = resolver.conflicting_pins(candidate: T.must(versions[name]), updated_versions: versions)
            return nil unless conflicts

            conflicts
          end.uniq
        end

        sig do
          params(
            name: String,
            version: String,
            versions: T::Hash[String, Dependabot::Version],
            resolvers: T::Hash[String, PipVersionResolver]
          ).returns(T::Boolean)
        end
        def add_group_peer?(name:, version:, versions:, resolvers:)
          return false if versions.key?(name)

          peer = @grouped_dependencies.find do |dep|
            NameNormaliser.normalise(dep.name) == name &&
              dep.version == version && dep.directory == dependency.directory
          end
          return false unless peer

          peer_resolver = resolver_for_group_peer(peer)
          candidate = peer_resolver.latest_group_candidate(resolvers: resolvers, versions: versions)
          return false unless candidate

          versions[name] = candidate
          resolvers[name] = peer_resolver
          true
        end

        sig do
          params(
            candidate: Dependabot::Version,
            pinned_dependencies: T::Array[[String, String]],
            required_names: T::Array[String]
          ).returns(T.nilable(T::Array[[String, String]]))
        end
        def reverse_conflicting_pins(candidate:, pinned_dependencies:, required_names:)
          pinned_dependencies.reject do |name, version|
            required = required_names.include?(name)
            requirements, metadata_available = transitive_requirement_for(
              name: name,
              version: version,
              optional: !required
            )
            return nil if required && !metadata_available

            unless metadata_available
              Dependabot.logger.warn("Skipping unavailable Python peer metadata for #{name}@#{version}")
              next true
            end

            requirements_allow_version?(requirements, candidate)
          end
        rescue OptionalMetadataBudgetExceeded => e
          Dependabot.logger.warn(e.message)
          nil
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
          conflicting_pins(candidate: candidate)&.empty? || false
        end

        sig do
          params(requirements: T::Array[String], version: T.any(String, Dependabot::Version)).returns(T::Boolean)
        end
        def requirements_allow_version?(requirements, version)
          requirements.all? do |requirement|
            Python::Requirement.new(requirement).satisfied_by?(version)
          rescue Gem::Requirement::BadRequirementError
            # Ignore unsupported metadata while still enforcing other valid requirements.
            true
          end
        end

        sig do
          params(
            candidate: Dependabot::Version,
            versions: T::Hash[String, Dependabot::Version]
          ).returns(T::Boolean)
        end
        def candidate_compatible_with_selected_versions?(candidate, versions)
          requirements = candidate_metadata_requirements(candidate)
          return false unless requirements

          versions.all? do |name, version|
            peer_requirements = requirements.filter_map do |entry|
              parse_target_requirement(entry, target_name: name)
            end
            requirements_allow_version?(peer_requirements, version)
          end
        end

        sig do
          params(candidate: Dependabot::Version, pinned_dependencies: T::Array[[String, String]])
            .returns(T.nilable(T::Array[[String, String]]))
        end
        def candidate_conflicting_pins(candidate:, pinned_dependencies:)
          requires_dist = candidate_metadata_requirements(candidate)
          return nil unless requires_dist

          pinned_dependencies.reject do |name, version|
            requirements = requires_dist.filter_map do |entry|
              parse_target_requirement(entry, target_name: name)
            end

            requirements_allow_version?(requirements, version)
          end
        end

        sig { params(peer: Dependabot::Dependency).returns(PipVersionResolver) }
        def resolver_for_group_peer(peer)
          PipVersionResolver.new(
            dependency: peer,
            dependency_files: dependency_files,
            credentials: credentials,
            ignored_versions: @grouped_dependency_ignored_versions.fetch(group_peer_identity(peer), []),
            security_advisories: @grouped_dependency_security_advisories.fetch(group_peer_identity(peer), []),
            update_cooldown: @update_cooldown,
            regenerates_compiled_requirements: @regenerates_compiled_requirements,
            dependency_group: @dependency_group,
            grouped_dependency_ignored_versions: @grouped_dependency_ignored_versions,
            grouped_dependency_security_advisories: @grouped_dependency_security_advisories,
            grouped_dependency_directory: @grouped_dependency_directory,
            grouped_dependencies: @grouped_dependencies
          )
        end

        sig { params(peer: Dependabot::Dependency).returns([String, String]) }
        def group_peer_identity(peer)
          [peer.directory || @grouped_dependency_directory || "", NameNormaliser.normalise(peer.name)]
        end

        sig { params(peer: Dependabot::Dependency, candidate: Dependabot::Version).returns(T::Boolean) }
        def group_candidate_allowed?(peer, candidate)
          return false unless plain_requirements_peer?(peer)
          return false unless peer.version && candidate > Python::Version.new(peer.version)
          return false if security_advisories.any? { |advisory| advisory.affects_version?(candidate) }

          candidate_allowed_by_update_types?(peer, candidate)
        end

        sig { params(peer: Dependabot::Dependency, candidate: Dependabot::Version).returns(T::Boolean) }
        def candidate_allowed_by_update_types?(peer, candidate)
          update_types = @dependency_group&.update_types
          return true unless update_types

          current_parts = Python::Version.new(T.must(peer.version)).semver_parts
          candidate_parts = candidate.semver_parts
          return false unless current_parts && candidate_parts

          index = (0..2).find { |i| candidate_parts[i] != current_parts[i] }
          index ? update_types.include?(T.must(%w(major minor patch)[index])) : false
        end

        sig { params(peer: Dependabot::Dependency).returns(T::Boolean) }
        def plain_requirements_peer?(peer)
          unsupported_filenames = %w(Pipfile pyproject.toml)
          peer.requirements.all? do |req|
            file = req.file
            file && !file.end_with?(".in", ".lock") && !unsupported_filenames.include?(File.basename(file))
          end
        end

        sig { returns(T::Boolean) }
        def pyproject_scope_ambiguous_for_constraints?
          pyproject_files.length > 1 && relevant_pyproject_files_for_dependency.empty?
        end

        sig { returns(T::Boolean) }
        def constraints_dependency?
          normalized_requirement_files.any? do |raw_file, normalized_file|
            constraints_file_path?(raw_file: raw_file, normalized_file: normalized_file)
          end
        end

        sig { returns(T::Boolean) }
        def constraints_dependency_has_compiled_consumer?
          return false if @regenerates_compiled_requirements
          return false unless constraints_dependency?

          constraint_paths = normalized_requirement_files.filter_map do |raw_file, normalized_file|
            normalized_file if constraints_file_path?(raw_file: raw_file, normalized_file: normalized_file)
          end
          manifests = dependency_files.select { |file| file.name.end_with?(".in") }
          matcher = PipCompileFileMatcher.new(manifests)

          dependency_files.any? do |file|
            compiled_consumer_references_constraints?(file, matcher, constraint_paths)
          end
        end

        sig do
          params(
            file: Dependabot::DependencyFile,
            matcher: PipCompileFileMatcher,
            constraint_paths: T::Array[String]
          ).returns(T::Boolean)
        end
        def compiled_consumer_references_constraints?(file, matcher, constraint_paths)
          manifests = matcher.manifests_for_pip_compile_lockfile(file)
          return false if manifests.empty? || !compiled_file_includes_dependency?(file)

          manifests.any? { |manifest| manifest_references_constraint?(manifest, constraint_paths) }
        end

        sig { params(file: Dependabot::DependencyFile).returns(T::Boolean) }
        def compiled_file_includes_dependency?(file)
          T.must(file.content).each_line.any? do |line|
            match = line.match(RequirementParser::INSTALL_REQ_WITH_REQUIREMENT)
            match && NameNormaliser.normalise(T.must(match[:name])) == NameNormaliser.normalise(dependency.name)
          end
        end

        sig do
          params(manifest: Dependabot::DependencyFile, constraint_paths: T::Array[String])
            .returns(T::Boolean)
        end
        def manifest_references_constraint?(manifest, constraint_paths)
          T.must(manifest.content).each_line.any? do |line|
            path = constraint_path_from_line(line)
            path && constraint_paths.include?(resolve_constraint_path(path: path, declaring_file: manifest))
          end
        end

        sig { params(raw_file: String, normalized_file: String).returns(T::Boolean) }
        def constraints_file_path?(raw_file:, normalized_file:)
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
          pyproject_document_for(pyproject).pip_dependencies.filter_map do |entry|
            exact_pin_from(entry)
          end
        end

        # Exact pins for other packages in the constraints file(s) that declare
        # this dependency, e.g. `pydantic==2.13.5` alongside `pydantic-core`.
        sig { returns(T::Array[[String, String]]) }
        def pinned_constraints_file_dependencies
          constraint_paths = normalized_requirement_files.filter_map do |raw_file, normalized_file|
            normalized_file if constraints_file_path?(raw_file:, normalized_file:)
          end
          constraint_files_from_paths(constraint_paths).flat_map do |file|
            pinned_dependencies_from_constraint_file(file)
          end
        end

        sig { params(paths: T::Array[String]).returns(T::Array[Dependabot::DependencyFile]) }
        def constraint_files_from_paths(paths)
          pending_paths = T.let(paths.uniq, T::Array[String])
          visited_paths = T.let({}, T::Hash[String, T::Boolean])
          constraint_files = T.let([], T::Array[Dependabot::DependencyFile])

          until pending_paths.empty?
            path = T.must(pending_paths.shift)
            next if visited_paths[path]

            visited_paths[path] = true
            file = dependency_files.find { |candidate| normalize_path(candidate.name) == path }
            next unless file

            constraint_files << file
            pending_paths.concat(requirement_constraints_from_file(file))
          end

          constraint_files
        end

        sig { params(file: Dependabot::DependencyFile).returns(T::Array[[String, String]]) }
        def pinned_dependencies_from_constraint_file(file)
          # Keep full-line comments' newlines so they end any pending continuation.
          content = file.content.to_s.gsub(/^[ \t]*#[^\r\n]*/, "").gsub(/\\(?:\r?\n|\z)/, "")
          content.each_line.filter_map do |line|
            entry = constraints_line_entry(line)
            exact_pin_from(entry) if entry
          end
        end

        sig { params(line: String).returns(T.nilable(String)) }
        def constraints_line_entry(line)
          entry = strip_unquoted_constraints_suffix(line).strip
          return nil if entry.empty? || entry.start_with?("-")

          entry
        end

        sig { params(line: String).returns(String) }
        # rubocop:disable-next Metrics/PerceivedComplexity
        def strip_unquoted_constraints_suffix(line)
          quote = T.let(nil, T.nilable(String))
          escaped = T.let(false, T::Boolean)

          line.each_char.with_index do |char, index|
            if quote
              if escaped
                escaped = false
              elsif char == "\\"
                escaped = true
              elsif char == quote
                quote = nil
              end
              next
            end

            if char == "'" || char == '"'
              quote = char
              next
            end

            preceded_by_space = index.positive? && T.must(line[index - 1]).match?(/\s/)
            return T.must(line[0...index]) if char == "#" && (index.zero? || preceded_by_space)
            return T.must(line[0...index]) if char == "-" && line[index + 1] == "-" && preceded_by_space
          end

          line
        end

        sig { params(entry: String).returns(T.nilable([String, String])) }
        def exact_pin_from(entry)
          requirement_string, marker = split_requirement_and_marker(entry)
          return nil unless marker_satisfied_for_python?(marker)
          return nil if requirement_string.nil? || requirement_string.empty?

          parsed = requirement_string.match(
            /\A(?<name>[A-Za-z0-9][A-Za-z0-9._\-]*)(?:\[[^\]]+\])?\s*(?<specifiers>\(.*\)|[<>=!~].*)\z/
          )
          return nil unless parsed

          version = concrete_exact_version(T.must(parsed[:specifiers]))
          return nil unless version

          dep_name = NameNormaliser.normalise(T.must(parsed[:name]))
          return nil if dep_name == NameNormaliser.normalise(dependency.name)

          [dep_name, version]
        rescue Gem::Requirement::BadRequirementError
          nil
        end

        sig { params(specifiers: String).returns(T.nilable(String)) }
        def concrete_exact_version(specifiers)
          specifiers = specifiers.delete_prefix("(").delete_suffix(")")
          exact_operators = %w(= == ===)
          python_requirement = Python::Requirement.new(specifiers)
          parsed_specifiers = T.cast(
            python_requirement.requirements,
            T::Array[[String, Gem::Version]]
          )
          exact_versions = parsed_specifiers.filter_map do |operator, version|
            version.to_s if exact_operators.include?(operator)
          end.uniq
          exact_versions.find { |version| python_requirement.satisfied_by?(version) }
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

        sig do
          params(name: String, version: String, optional: T::Boolean)
            .returns([T::Array[String], T::Boolean])
        end
        def transitive_requirement_for(name:, version:, optional:)
          cache_key = "#{name}@#{version}"
          if @transitive_requirements_cache.key?(cache_key)
            requirements = T.must(@transitive_requirements_cache[cache_key])
            available = T.must(@transitive_requirement_available_cache[cache_key])
            return [requirements, available]
          end

          response, metadata_available = dependency_metadata_response(name: name, version: version, optional: optional)
          unless response
            @transitive_requirements_cache[cache_key] = []
            @transitive_requirement_available_cache[cache_key] = metadata_available
            return [[], metadata_available]
          end

          requirements, metadata_available = requirements_for_target_dependency(response, name: name, version: version)

          @transitive_requirements_cache[cache_key] = requirements
          @transitive_requirement_available_cache[cache_key] = metadata_available
          [requirements, metadata_available]
        end

        sig do
          params(
            name: String,
            version: String,
            optional: T::Boolean,
            bypass_registry_error_cache: T::Boolean
          )
            .returns([T.nilable(Excon::Response), T::Boolean])
        end
        def dependency_metadata_response(name:, version:, optional: false, bypass_registry_error_cache: false)
          had_transport_error = T.let(false, T::Boolean)
          saw_not_found = T.let(false, T::Boolean)
          budget_error = T.let(nil, T.nilable(OptionalMetadataBudgetExceeded))

          registry_json_urls.each do |registry_url|
            url = "#{registry_url}#{name}/#{version}/json/"
            response = PipVersionResolver.fetch_metadata(
              credentials: credentials,
              url: url,
              optional: optional,
              bypass_registry_error_cache: bypass_registry_error_cache
            )
            return [response, true] if response.status == 200

            if response.status == 404
              saw_not_found = true
            else
              had_transport_error = true
              Dependabot.logger.warn(
                "Unexpected python dependency metadata response #{response.status} for #{name}@#{version}"
              )
            end
          rescue OptionalMetadataBudgetExceeded => e
            budget_error = e
          rescue Excon::Error::Timeout, Excon::Error::Socket, URI::InvalidURIError
            had_transport_error = true
            Dependabot.logger.warn("Failed to fetch python dependency metadata for #{name}@#{version}")
            next
          end

          raise budget_error if budget_error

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

        sig { params(response: Excon::Response, name: String, version: String).returns([T::Array[String], T::Boolean]) }
        def requirements_for_target_dependency(response, name:, version:)
          requires_dist = requires_dist_from_response(response)
          return [[], true] unless requires_dist

          parsed_requirements = requires_dist.filter_map do |requirement_string|
            parse_target_requirement(requirement_string)
          end.uniq

          [parsed_requirements, true]
        rescue JSON::ParserError
          Dependabot.logger.warn("Failed to parse Python dependency metadata for #{name}@#{version}")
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

        sig { params(requirement_string: String, target_name: String).returns(T.nilable(String)) }
        def parse_target_requirement(requirement_string, target_name: dependency.name)
          package_requirement, marker = split_requirement_and_marker(requirement_string)
          return nil unless marker_satisfied_for_python?(marker)
          return nil if package_requirement.nil?

          # Metadata may use either `name (==1.0)` or the bare PEP 508 form `name==1.0`.
          match = package_requirement.match(
            /\A(?<name>[A-Za-z0-9][A-Za-z0-9._\-]*)(?:\[[^\]]+\])?\s*
              (?:\((?<parenthesized>[^)]*)\)|(?<bare>[<>=!~].*))?\z/x
          )
          return nil unless match

          return nil unless NameNormaliser.normalise(T.must(match[:name])) == NameNormaliser.normalise(target_name)

          (match[:parenthesized] || match[:bare])&.strip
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
