# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/errors"
require "dependabot/git_commit_checker"
require "dependabot/logger"
require "dependabot/package/npm_registry_package"
require "dependabot/npm_and_yarn/dependency_files_filterer"
require "dependabot/npm_and_yarn/file_parser"
require "dependabot/npm_and_yarn/file_updater"
require "dependabot/npm_and_yarn/file_updater/npmrc_builder"
require "dependabot/npm_and_yarn/file_updater/package_json_preparer"
require "dependabot/npm_and_yarn/helpers"
require "dependabot/npm_and_yarn/native_helpers"
require "dependabot/npm_and_yarn/pnpm_error_message"
require "dependabot/npm_and_yarn/package_name"
require "dependabot/npm_and_yarn/requirement"
require "dependabot/npm_and_yarn/update_checker"
require "dependabot/npm_and_yarn/version"
require "dependabot/shared_helpers"
require "dependabot/update_checkers/npm_dependency_update"
require "dependabot/update_checkers/peer_dependency_conflict"

# rubocop:disable-next Metrics/ClassLength
module Dependabot
  module NpmAndYarn
    class UpdateChecker
      class VersionResolver
        extend T::Sig

        require_relative "latest_version_finder"

        PeerDependencyConflict = Dependabot::UpdateCheckers::PeerDependencyConflict
        DependencyUpdate = T.type_alias { Dependabot::UpdateCheckers::NpmDependencyUpdate }

        TIGHTLY_COUPLED_MONOREPOS = T.let(
          {
            "vue" => %w(vue vue-template-compiler)
          }.freeze,
          T::Hash[String, T::Array[String]]
        )

        # Maximum number of older versions to check when the latest version
        # triggers a pnpm trust downgrade or release-age block. Prevents excessive
        # subprocess spawning for packages with many published versions.
        MAX_TRUST_DOWNGRADE_FALLBACK_ATTEMPTS = 5

        # No version of a package pnpm has to resolve is old enough for the minimumReleaseAge window.
        PNPM_RELEASE_AGE_ERROR = /ERR_PNPM_NO_MATURE_MATCHING_VERSION/

        # Why pnpm refuses a version, as named in the logs.
        TRUST_DOWNGRADE = "trust downgrade"
        RELEASE_AGE_BLOCK = "release-age block"

        # Error message returned by `yarn add` (for Yarn classic):
        # " > @reach/router@1.2.1" has incorrect peer dependency "react@15.x || 16.x || 16.4.0-alpha.0911da3"
        # "workspace-aggregator-<random-string> > test > react-dom@15.6.2" has incorrect peer dependency "react@^15.6.2"
        # " > react-burger-menu@1.9.9" has unmet peer dependency "react@>=0.14.0 <16.0.0"
        YARN_PEER_DEP_ERROR_REGEX =
          /
            \s>\s(?<requiring_dep>[^>"]+)"\s
            has\s(incorrect|unmet)\speer\sdependency\s
            "(?<required_dep>[^"]+)"
          /x

        # Error message returned by `yarn add` (for Yarn berry):
        # YN0060: │ eve-roster@workspace:. provides jest (p8d618) \
        # with version 29.3.0, which doesn't satisfy \
        # what ts-jest requests\n
        YARN_BERRY_PEER_DEP_ERROR_REGEX =
          /
            YN0060:.+\sprovides\s(?<required_dep>.+?)\s\((?<info_hash>\w+)\).+what\s(?<requiring_dep>.+?)\srequests
          /x

        # Error message returned by `yarn add` (for Yarn berry v4):
        # YN0060: │ react is listed by your project with version 15.2.0, \
        # which doesn't satisfy what react-dom (p89012) requests (^16.0.0).
        # Newer Yarn puts the peer identifier after the provided version instead:
        # YN0060: │ react is listed by your project with version 15.2.0 (p89012), \
        # which doesn't satisfy what react-dom requests (^16.0.0).
        # When more than one package requests the peer, Yarn names the first and
        # switches to the plural verb:
        # YN0060: │ react is listed by your project with version 15.2.0 (p89012), \
        # which doesn't satisfy what react-dom and other dependencies request \
        # (but they have non-overlapping ranges!).
        YARN_BERRY_V4_PEER_DEP_ERROR_REGEX =
          /
            YN0060:.+\s(?<required_dep>.+?)\sis\s.+what\s(?<requiring_dep>.+?)(?:\s\((?<info_hash>\w+)\))?
            \s(?:requests|and\sother\sdependencies\srequest)
          /x

        # Error message returned by `pnpm update`:
        # └─┬ react-dom 15.7.0
        #   └── ✕ unmet peer react@^15.7.0: found 16.3.1
        PNPM_PEER_DEP_ERROR_REGEX =
          /
            ┬\s(?<requiring_dep>[^\n]+)\n
            [^\n]*✕\sunmet\speer\s(?<required_dep>[^:]+):
          /mx
        PNPM_V11_PEER_DEP_CHECK_HINT = 'Run "pnpm peers check" to list them.'
        PNPM_V11_PEER_DEP_ERROR_REGEX = /^✕\s(?:unmet|missing|conflicting)\speer\s/

        # Error message returned by `npm install` (for NPM 6):
        # react-dom@15.2.0 requires a peer of react@^15.2.0 \
        # but none is installed. You must install peer dependencies yourself.
        NPM6_PEER_DEP_ERROR_REGEX =
          /
            (?<requiring_dep>[^\s]+)\s
            requires\sa\speer\sof\s
            (?<required_dep>.+?)\sbut\snone\sis\sinstalled.
          /x

        # Error message returned by `npm install` (for NPM 8):
        # npm ERR! Could not resolve dependency:
        # npm ERR! peer react@"^16.14.0" from react-dom@16.14.0
        #
        # or with two semver constraints:
        # npm ERR! Could not resolve dependency:
        # npm ERR! peer @opentelemetry/api@">=1.0.0 <1.1.0" from @opentelemetry/context-async-hooks@1.0.1
        NPM8_PEER_DEP_ERROR_REGEX =
          /
            npm\s(?:WARN|ERR!)\sCould\snot\sresolve\sdependency:\n
            npm\s(?:WARN|ERR!)\speer\s(?<required_dep>\S+@\S+(\s\S+)?)\sfrom\s(?<requiring_dep>\S+@\S+)
          /x

        sig do
          params(
            dependency: Dependabot::Dependency,
            dependency_files: T::Array[Dependabot::DependencyFile],
            credentials: T::Array[Dependabot::Credential],
            latest_allowable_version: T.nilable(T.any(String, Gem::Version)),
            latest_version_finder: PackageLatestVersionFinder,
            repo_contents_path: T.nilable(String),
            dependency_group: T.nilable(Dependabot::DependencyGroup),
            raise_on_ignored: T::Boolean,
            security_updates_only: T::Boolean,
            update_cooldown: T.nilable(Dependabot::Package::ReleaseCooldownOptions)
          ).void
        end
        def initialize(
          dependency:,
          dependency_files:,
          credentials:,
          latest_allowable_version:,
          latest_version_finder:,
          repo_contents_path:,
          dependency_group: nil,
          raise_on_ignored: false,
          security_updates_only: false,
          update_cooldown: nil
        )
          @dependency               = dependency
          @dependency_files         = dependency_files
          @credentials              = credentials
          @latest_allowable_version = latest_allowable_version
          @dependency_group = dependency_group

          @latest_version_finder = T.let({}, T::Hash[Dependabot::Dependency, PackageLatestVersionFinder])
          @latest_version_finder[dependency] = latest_version_finder
          @repo_contents_path = repo_contents_path
          @raise_on_ignored = raise_on_ignored
          @security_updates_only = security_updates_only
          @update_cooldown = update_cooldown

          @types_package = T.let(nil, T.nilable(Dependabot::Dependency))
          @original_package = T.let(nil, T.nilable(Dependabot::Dependency))
          @latest_types_package_version = T.let(nil, T.nilable(Dependabot::Version))
          @dependency_files_builder = T.let(nil, T.nilable(DependencyFilesBuilder))
          # @latest_resolvable_version = T.let(nil, T.nilable(T.any(String, Gem::Version)))
          @resolve_latest_previous_version = T.let({}, T::Hash[Dependabot::Dependency, T.nilable(String)])
          @paths_requiring_update_check = T.let(nil, T.nilable(T::Array[String]))
          @top_level_dependencies = T.let(nil, T.nilable(T::Array[Dependabot::Dependency]))
          # @peer_dependency_errors_checked = T.let(false, T::Boolean)
          @old_peer_dependency_errors = T.let(
            nil, T.nilable(T::Array[PeerDependencyConflict])
          )
          @peer_dependency_errors = T.let(nil, T.nilable(T::Array[PeerDependencyConflict]))
          @pnpm_block_reason = T.let(nil, T.nilable(String))
        end

        sig { returns(T.nilable(T.any(String, Gem::Version))) }
        def latest_resolvable_version
          return latest_allowable_version if git_dependency?(dependency)
          return if part_of_tightly_locked_monorepo?
          return if types_update_available?
          return if original_package_update_available?

          # Trigger peer dependency check which also detects trust downgrades
          has_unmet_peers = relevant_unmet_peer_dependencies.any?

          if @pnpm_block_reason
            Dependabot.logger.info(
              "pnpm #{@pnpm_block_reason} detected for #{dependency.name}@#{latest_allowable_version}, " \
              "trying older versions"
            )
            return find_version_not_blocked_by_pnpm
          end

          return latest_allowable_version unless has_unmet_peers

          satisfying_versions.first
        end

        sig { returns(T::Boolean) }
        def latest_version_resolvable_with_full_unlock?
          return false if dependency_updates_from_full_unlock.nil?

          true
        end

        sig do
          params(
            updated_version: T.nilable(T.any(String, Gem::Version))
          ).returns(T.nilable(T.any(String, Gem::Version)))
        end
        def latest_resolvable_previous_version(updated_version)
          resolve_latest_previous_version(dependency, updated_version)
        end

        # rubocop:disable Metrics/PerceivedComplexity
        sig { returns(T.nilable(T::Array[DependencyUpdate])) }
        def dependency_updates_from_full_unlock
          return if git_dependency?(dependency)
          return updated_monorepo_dependencies if part_of_tightly_locked_monorepo?
          return if newly_broken_peer_reqs_from_dep.any?
          return if original_package_update_available?

          updates = T.let([], T::Array[DependencyUpdate])
          updates << {
            dependency: dependency,
            version: latest_allowable_version,
            previous_version: latest_resolvable_previous_version(latest_allowable_version)
          }
          newly_broken_peer_reqs_on_dep.each do |peer_req|
            # A group update changes another member only when it processes that member
            return nil if dependency_group

            dep_name = peer_req.requiring_dep_name
            dep = top_level_dependencies.find { |d| d.name == dep_name }

            # Can't handle reqs from sub-deps or git source deps (yet)
            return nil if dep.nil?
            return nil if git_dependency?(dep)

            updated_version =
              latest_version_of_dep_with_satisfied_peer_reqs(dep)
            return nil unless updated_version

            updates << {
              dependency: dep,
              version: updated_version,
              previous_version: resolve_latest_previous_version(
                dep, updated_version
              )
            }
          end
          updates += updated_types_dependencies if types_update_available?
          updates.uniq
        end
        # rubocop:enable Metrics/PerceivedComplexity

        private

        sig { returns(Dependabot::Dependency) }
        attr_reader :dependency

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        attr_reader :dependency_files

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig { returns(T.nilable(T.any(String, Gem::Version))) }
        attr_reader :latest_allowable_version

        sig { returns(T.nilable(String)) }
        attr_reader :repo_contents_path

        sig { returns(T.nilable(Dependabot::DependencyGroup)) }
        attr_reader :dependency_group

        sig { returns(T.nilable(Dependabot::Package::ReleaseCooldownOptions)) }
        attr_reader :update_cooldown

        sig { returns(T::Boolean) }
        attr_reader :raise_on_ignored

        sig { params(error: SharedHelpers::HelperSubprocessFailed).returns(T::Boolean) }
        def trust_downgrade_error?(error)
          PnpmErrorMessage.normalize(error.message).include?("ERR_PNPM_TRUST_DOWNGRADE")
        end

        # A release-age block means this version needs a release pnpm's window excludes, so the next eligible
        # version can still work. Security updates bypass the window, so they never treat it as a block.
        sig { params(error: SharedHelpers::HelperSubprocessFailed).returns(T::Boolean) }
        def release_age_block_detected?(error)
          return false if @security_updates_only
          return false unless PnpmErrorMessage.normalize(error.message).match?(PNPM_RELEASE_AGE_ERROR)

          Dependabot.logger.warn(
            "pnpm release-age block detected during peer dependency check; version will be skipped"
          )
          @pnpm_block_reason = RELEASE_AGE_BLOCK
          true
        end
        sig { params(dep: Dependabot::Dependency).returns(PackageLatestVersionFinder) }
        def latest_version_finder(dep)
          @latest_version_finder[dep] ||=
            PackageLatestVersionFinder.new(
              dependency: dep,
              dependency_files: dependency_files,
              credentials: credentials,
              cooldown_options: update_cooldown,
              ignored_versions: [],
              security_advisories: [],
              security_updates_only: @security_updates_only,
              raise_on_ignored: raise_on_ignored
            )
        end

        # Iterates through versions below the latest_allowable_version (which pnpm blocked through a trust
        # downgrade or the release-age window) to find the highest one pnpm accepts. Returns nil if no such
        # version exists (or the only option is the current version).
        sig { returns(T.nilable(T.any(String, Gem::Version))) }
        def find_version_not_blocked_by_pnpm
          current_version = version_for_dependency(dependency)
          candidate_versions = latest_version_finder(dependency)
                               .releases_outside_cooldown
                               .map(&:version)
                               .select { |v| v < version_class.new(latest_allowable_version.to_s) }
                               .select { |v| current_version.nil? || v > current_version }
                               .sort
                               .reverse
                               .first(MAX_TRUST_DOWNGRADE_FALLBACK_ATTEMPTS)

          candidate_versions.each do |candidate|
            next if version_blocked_by_pnpm?(candidate)

            Dependabot.logger.info(
              "Found #{dependency.name}@#{candidate} not blocked by pnpm"
            )
            return candidate
          end

          Dependabot.logger.info(
            "No version of #{dependency.name} found that pnpm does not block " \
            "(checked #{candidate_versions.length} versions)"
          )
          nil
        end

        # Why pnpm blocked the version last probed, if it did.
        sig { returns(T.nilable(String)) }
        def current_pnpm_block_reason
          @pnpm_block_reason
        end

        # Checks whether a specific version is blocked by pnpm's trust policy or release-age window by running
        # the peer dependency check and inspecting the block reason.
        # Saves and restores instance state to avoid polluting the caller's context.
        sig { params(version: Gem::Version).returns(T::Boolean) }
        def version_blocked_by_pnpm?(version)
          saved_block_reason = @pnpm_block_reason
          saved_peer_errors = @peer_dependency_errors

          @pnpm_block_reason = nil
          @peer_dependency_errors = nil

          fetch_peer_dependency_errors(version: version)

          reason = current_pnpm_block_reason
          if reason
            Dependabot.logger.info(
              "pnpm #{reason} also detected for #{dependency.name}@#{version}, skipping"
            )
          end
          !reason.nil?
        ensure
          @pnpm_block_reason = saved_block_reason
          @peer_dependency_errors = saved_peer_errors
        end

        # rubocop:disable Metrics/PerceivedComplexity
        sig do
          params(
            dep: Dependabot::Dependency,
            updated_version: T.nilable(T.any(String, Gem::Version))
          ).returns(T.nilable(String))
        end
        def resolve_latest_previous_version(dep, updated_version)
          return dep.version if dep.version

          @resolve_latest_previous_version[dep] ||= begin
            relevant_versions = latest_version_finder(dependency)
                                .possible_previous_releases
                                .map(&:version)
            reqs = dep.requirements.filter_map(&:requirement_string)
                      .map { |r| requirement_class.requirements_array(r) }

            # Pick the lowest version from the max possible version from all
            # requirements. This matches the logic when combining the same
            # dependency in DependencySet from multiple manifest files where we
            # pick the lowest version from the duplicates.
            latest_previous_version = reqs.flat_map do |req|
              relevant_versions.select do |version|
                req.any? { |r| r.satisfied_by?(version) }
              end.max
            end.min&.to_s

            # Handle cases where the latest resolvable previous version is the
            # latest version. This often happens if you don't have lockfiles and
            # have requirements update strategy set to bump_versions, where an
            # update might go from ^1.1.1 to ^1.1.2 (both resolve to 1.1.2).
            if updated_version.to_s == latest_previous_version
              nil
            else
              latest_previous_version
            end
          end
        end
        # rubocop:enable Metrics/PerceivedComplexity

        sig { returns(T::Boolean) }
        def part_of_tightly_locked_monorepo?
          monorepo_dependencies.count > 1
        end

        sig { returns(T::Array[Dependabot::Dependency]) }
        def monorepo_dependencies
          monorepo_dep_names =
            TIGHTLY_COUPLED_MONOREPOS.values
                                     .find { |deps| deps.include?(dependency.name) }
          return [] unless monorepo_dep_names

          top_level_dependencies.select { |dep| monorepo_dep_names.include?(dep.name) }
        end

        sig { returns(T.nilable(T::Array[DependencyUpdate])) }
        def updated_monorepo_dependencies
          updates = T.let([], T::Array[DependencyUpdate])
          monorepo_dependencies.each do |dep|
            next if git_dependency?(dep)
            next if dep.version &&
                    version_class.new(dep.version) >= latest_allowable_version

            updated_version =
              latest_version_finder(dep)
              .releases_outside_cooldown
              .map(&:version)
              .find { |v| v == latest_allowable_version }
            return nil unless updated_version

            updates << {
              dependency: dep,
              version: updated_version,
              previous_version: resolve_latest_previous_version(
                dep, updated_version
              )
            }
          end

          updates
        end

        sig { returns(T.nilable(Dependabot::Dependency)) }
        def types_package
          return @types_package if @types_package

          @types_package = begin
            types_package_name = PackageName.new(dependency.name).types_package_name
            top_level_dependencies.find { |d| types_package_name.to_s == d.name } if types_package_name
          end
          @types_package
        end

        sig { returns(T.nilable(Dependabot::Dependency)) }
        def original_package
          return @original_package if @original_package

          @original_package = begin
            original_package_name = PackageName.new(dependency.name).library_name
            top_level_dependencies.find { |d| original_package_name.to_s == d.name } if original_package_name
          end
          @original_package
        end

        sig { returns(T.nilable(Dependabot::Version)) }
        def latest_types_package_version
          types_pkg = types_package
          return unless types_pkg

          return @latest_types_package_version if @latest_types_package_version

          @latest_types_package_version = latest_version_finder(types_pkg).latest_version_from_registry
          @latest_types_package_version
        end

        sig { returns(T::Boolean) }
        def types_update_available?
          types_pkg = types_package
          return false unless types_pkg

          latest_types_version = latest_types_package_version
          return false unless latest_types_version

          latest_types_version = T.cast(latest_types_version, Version)

          latest_allowable_ver = latest_allowable_version
          return false unless latest_allowable_ver.is_a?(Version) && latest_allowable_ver.backwards_compatible_with?(
            latest_types_version
          )

          return false unless version_class.correct?(types_pkg.version)

          current_types_package_version = version_class.new(types_pkg.version)

          return false unless current_types_package_version < latest_types_version

          true
        end

        sig { returns(T::Boolean) }
        def original_package_update_available?
          original_pack = original_package
          return false unless original_pack

          return false unless version_class.correct?(original_pack.version)

          original_package_version = version_class.new(original_pack.version)

          latest_version = latest_version_finder(original_pack).latest_version_from_registry

          # If the latest version is within the scope of the current requirements,
          # latest_version will be nil. In such cases, there is no update available.
          return false if latest_version.nil?

          original_package_version < latest_version
        end

        sig { returns(T::Array[DependencyUpdate]) }
        def updated_types_dependencies
          package = T.must(types_package)
          version = T.must(latest_types_package_version)
          [{
            dependency: package,
            version: version,
            previous_version: resolve_latest_previous_version(package, version)
          }]
        end

        sig { returns(T::Array[PeerDependencyConflict]) }
        def peer_dependency_errors
          return @peer_dependency_errors if @peer_dependency_errors

          @peer_dependency_errors = fetch_peer_dependency_errors(version: latest_allowable_version)
          @peer_dependency_errors
        end

        sig { returns(T::Array[PeerDependencyConflict]) }
        def old_peer_dependency_errors
          return @old_peer_dependency_errors if @old_peer_dependency_errors

          version = version_for_dependency(dependency)

          @old_peer_dependency_errors = fetch_peer_dependency_errors(version: version)
          @old_peer_dependency_errors
        end

        sig do
          params(
            version: T.nilable(T.any(String, Gem::Version))
          ).returns(T::Array[PeerDependencyConflict])
        end
        def fetch_peer_dependency_errors(version:)
          # TODO: Add all of the error handling that the FileUpdater does
          # here (since problematic repos will be resolved here before they're
          # seen by the FileUpdater)
          base_dir = T.must(dependency_files.first).directory
          SharedHelpers.in_a_temporary_repo_directory(base_dir, repo_contents_path) do
            dependency_files_builder.write_temporary_dependency_files

            begin
              paths_requiring_update_check.flat_map do |path|
                run_checker(path: path, version: version)
              end
            ensure
              # The checkers rewrite the manifests and lockfiles on disk. pnpm,
              # for one, replaces a `catalog:` specifier with the pinned
              # version. When this runs in the repo's working tree the
              # FileUpdater reuses those files, so put the originals back.
              dependency_files_builder.write_temporary_dependency_files
            end
          end
        rescue SharedHelpers::HelperSubprocessFailed => e
          if trust_downgrade_error?(e)
            Dependabot.logger.warn(
              "pnpm trust downgrade detected during peer dependency check; version will be skipped"
            )
            @pnpm_block_reason = TRUST_DOWNGRADE
            return []
          end

          return [] if release_age_block_detected?(e)

          # Fall back to allowing the version through. Whatever error
          # occurred should be properly handled by the FileUpdater. We
          # can slowly migrate error handling to this class over time.
          []
        end

        # rubocop:disable Metrics/AbcSize
        sig { params(message: String).returns(T::Array[PeerDependencyConflict]) }
        def handle_peer_dependency_errors(message)
          errors = T.let([], T::Array[T::Hash[String, T.nilable(String)]])
          if message.match?(NPM6_PEER_DEP_ERROR_REGEX)
            message.scan(NPM6_PEER_DEP_ERROR_REGEX) do
              errors << T.must(Regexp.last_match).named_captures
            end
          elsif message.match?(NPM8_PEER_DEP_ERROR_REGEX)
            message.scan(NPM8_PEER_DEP_ERROR_REGEX) do
              errors << T.must(Regexp.last_match).named_captures
            end
          elsif message.match?(YARN_PEER_DEP_ERROR_REGEX)
            message.scan(YARN_PEER_DEP_ERROR_REGEX) do
              errors << T.must(Regexp.last_match).named_captures
            end
          elsif message.match?(YARN_BERRY_PEER_DEP_ERROR_REGEX)
            message.scan(YARN_BERRY_PEER_DEP_ERROR_REGEX) do
              errors << T.must(Regexp.last_match).named_captures
            end
          elsif message.match?(YARN_BERRY_V4_PEER_DEP_ERROR_REGEX)
            message.scan(YARN_BERRY_V4_PEER_DEP_ERROR_REGEX) do
              errors << T.must(Regexp.last_match).named_captures
            end
          elsif message.match?(PNPM_PEER_DEP_ERROR_REGEX)
            message.scan(PNPM_PEER_DEP_ERROR_REGEX) do
              captures = T.must(Regexp.last_match).named_captures
              T.must(captures["requiring_dep"]).tr!(" ", "@")
              errors << captures
            end
          elsif message.match?(PNPM_V11_PEER_DEP_ERROR_REGEX)
            errors.concat(pnpm_v11_peer_dependency_errors(message))
          else
            raise
          end
          errors.filter_map { |captures| PeerDependencyConflict.from_captures(captures) }
        end
        # rubocop:enable Metrics/AbcSize

        sig { params(message: String).returns(T::Array[T::Hash[String, T.nilable(String)]]) }
        def pnpm_v11_peer_dependency_errors(message)
          errors = T.let([], T::Array[T::Hash[String, T.nilable(String)]])
          required_name = T.let(nil, T.nilable(String))
          requirement = T.let(nil, T.nilable(String))

          message.each_line do |line|
            if (match = line.match(/^✕\s(?:unmet|missing|conflicting)\speer\s(?<name>.+)$/))
              required_name = match[:name]
              requirement = nil
            elsif (match = line.match(/^\s{4}(?<requirement>.+):$/))
              next unless required_name

              requirement = T.must(match[:requirement]).delete_prefix('"').delete_suffix('"')
            elsif (match = line.match(/^\s{6}(?<requiring_dep>.+)$/))
              next unless required_name && requirement

              errors << {
                "required_dep" => "#{required_name}@#{requirement}",
                "requiring_dep" => match[:requiring_dep]
              }
            end
          end

          errors
        end

        sig { returns(T::Array[PeerDependencyConflict]) }
        def relevant_unmet_peer_dependencies
          relevant_unmet_peer_dependencies =
            peer_dependency_errors.select do |dep|
              dep.requirement_name == dependency.name ||
                dep.requiring_dep_name == dependency.name
            end

          relevant_unmet_peer_dependencies.reject! { |conflict| met_by_group_update?(conflict) }

          return [] if relevant_unmet_peer_dependencies.empty?

          # Prune out any pre-existing warnings
          relevant_unmet_peer_dependencies.reject do |issue|
            old_peer_dependency_errors.any? { |old_issue| old_issue.same_dependencies?(issue) }
          end
        end

        sig { returns(T::Array[T.any(String, Gem::Version)]) }
        def satisfying_versions
          maximum_version = version_class.new(latest_allowable_version.to_s)
          latest_version_finder(dependency)
            .releases_outside_cooldown
            .select do |release|
              version = release.version
              next false if version > maximum_version
              next false unless satisfies_peer_reqs_on_dep?(version)
              next true if version == version_for_dependency(dependency)

              peer_requirements_of(dependency, release).all? do |name, requirement|
                dep = top_level_dependencies.find { |d| d.name == name }
                !dep.nil? && meets_peer_requirement?(dep, requirement)
              end
            end.map(&:version)
        end

        # A group update also moves the members that it did not process yet. A conflict with one of them goes away
        # only when the group update moves that member to a version that meets the peer requirement. A planned release
        # of a member accepts the new version of `dependency`.
        sig { params(conflict: PeerDependencyConflict).returns(T::Boolean) }
        def met_by_group_update?(conflict)
          return false unless dependency_group

          requires_dependency = conflict.requirement_name == dependency.name
          member_name = requires_dependency ? conflict.requiring_dep_name : conflict.requirement_name
          member = top_level_dependencies.find { |dep| dep.name == member_name }
          return false unless member && planned_release(member)

          # The requirements come from the registry, because a Yarn Berry error does not give the requirement. npm
          # shows only the first conflict, so all peer requirements of the new version must be met.
          release = new_version_release
          return false unless release

          requirements = peer_requirements_of(dependency, release)
          (requires_dependency || requirements.key?(member_name)) && peer_requirements_met?(requirements)
        end

        sig { returns(T.nilable(Dependabot::Package::PackageRelease)) }
        def new_version_release
          @new_version_release ||= T.let(
            latest_version_finder(dependency).possible_previous_releases.find do |candidate|
              candidate.version.to_s == latest_allowable_version.to_s
            end,
            T.nilable(Dependabot::Package::PackageRelease)
          )
        end

        # Whether the peer requirements are met after the group update, with `dependency` at its new version. A peer
        # that is not a top-level dependency counts as met.
        sig { params(requirements: T::Hash[String, String]).returns(T::Boolean) }
        def peer_requirements_met?(requirements)
          requirements.all? do |name, requirement|
            next peer_requirement_satisfied?(requirement, latest_allowable_version) if name == dependency.name

            dep = top_level_dependencies.find { |d| d.name == name }
            dep.nil? || meets_peer_requirement?(dep, requirement)
          end
        end

        # A peer requirement is met by the current version of `dep`, or by the version that the group update gives it
        sig { params(dep: Dependabot::Dependency, requirement: String).returns(T::Boolean) }
        def meets_peer_requirement?(dep, requirement)
          return git_dependency?(dep) if requirement.include?("/")

          peer_requirement_satisfied?(requirement, version_for_dependency(dep)) ||
            peer_requirement_satisfied?(requirement, planned_release(dep)&.version)
        end

        sig { params(requirement: String, version: T.nilable(T.any(String, Gem::Version))).returns(T::Boolean) }
        def peer_requirement_satisfied?(requirement, version)
          return false unless version

          candidate = version_class.new(version.to_s)
          requirement_class.requirements_array(requirement).any? { |r| r.satisfied_by?(candidate) }
        rescue Gem::Requirement::BadRequirementError
          false
        end

        sig do
          params(dep: Dependabot::Dependency, release: Dependabot::Package::PackageRelease)
            .returns(T::Hash[String, String])
        end
        def peer_requirements_of(dep, release)
          Dependabot::Package::NpmRegistryPackage.peer_dependencies(
            details: release.details,
            package_name: dep.name,
            version: release.version.to_s
          )
        end

        # The release to which the group update moves a member that it did not process yet. It is nil when the group
        # update does not change `dep`.
        sig { params(dep: Dependabot::Dependency).returns(T.nilable(Dependabot::Package::PackageRelease)) }
        def planned_release(dep)
          group = dependency_group
          return unless group

          ignored_versions = group.pending_members[dep.name]
          return unless ignored_versions

          planned_releases = @planned_releases ||= T.let(
            {}, T.nilable(T::Hash[String, T.nilable(Dependabot::Package::PackageRelease)])
          )
          return planned_releases[dep.name] if planned_releases.key?(dep.name)

          # In a cycle of peer requirements, the member that is already in progress stays at its current version
          planned_releases[dep.name] = nil
          planned_releases[dep.name] = find_planned_release(dep, ignored_versions)
        end

        sig do
          params(dep: Dependabot::Dependency, ignored_versions: T::Array[String])
            .returns(T.nilable(Dependabot::Package::PackageRelease))
        end
        def find_planned_release(dep, ignored_versions)
          finder = PackageLatestVersionFinder.new(
            dependency: dep,
            dependency_files: dependency_files,
            credentials: credentials,
            ignored_versions: ignored_versions,
            security_advisories: [],
            security_updates_only: @security_updates_only,
            cooldown_options: update_cooldown
          )
          version = finder.latest_version_from_registry
          return unless version && group_moves_to?(dep, version)

          # The checker of `dep` does not use a release that has a peer requirement that stays unmet
          release = finder.possible_previous_releases.find { |candidate| candidate.version == version }
          release if release && peer_requirements_met?(peer_requirements_of(dep, release))
        end

        # Applies the "update-types" rule of Dependabot::Updater::SemverGroupingRules, which this gem cannot load
        sig { params(dep: Dependabot::Dependency, new_version: Gem::Version).returns(T::Boolean) }
        def group_moves_to?(dep, new_version)
          current = version_for_dependency(dep)
          return false unless current && new_version > version_class.new(current.to_s)

          update_types = dependency_group&.update_types
          return true unless update_types

          # Like that rule, use the locked version, and do not move a member that has no locked version
          locked = dep.version
          return false unless locked && version_class.correct?(locked)

          locked_version = version_class.new(locked)
          index = (0..2).find { |i| new_version.segments.fetch(i, 0) != locked_version.segments.fetch(i, 0) }
          !index.nil? && update_types.include?(%w(major minor patch).fetch(index))
        end

        sig { params(version: T.nilable(T.any(String, Gem::Version))).returns(T::Boolean) }
        def satisfies_peer_reqs_on_dep?(version)
          newly_broken_peer_reqs_on_dep.all? do |peer_req|
            req = peer_req.requirement_version

            # Git requirements can't be satisfied by a version
            next false if req&.include?("/")

            reqs = requirement_class.requirements_array(req)
            reqs.any? { |r| r.satisfied_by?(version) }
          rescue Gem::Requirement::BadRequirementError
            false
          end
        end

        sig { params(dep: Dependabot::Dependency).returns(T.nilable(T.any(String, Gem::Version))) }
        def latest_version_of_dep_with_satisfied_peer_reqs(dep)
          dependency_version = version_for_dependency(dep)
          release =
            latest_version_finder(dep)
            .releases_outside_cooldown
            .find do |candidate|
              version = candidate.version

              next false unless !dependency_version || version > dependency_version

              peer_requirements = Dependabot::Package::NpmRegistryPackage.peer_dependencies(
                details: candidate.details,
                package_name: dep.name,
                version: version.to_s
              )
              peer_requirements.all? do |peer_dep_name, req|
                # Can't handle multiple peer dependencies
                next false unless peer_dep_name == dependency.name
                next git_dependency?(dependency) if req.include?("/")

                reqs = requirement_class.requirements_array(req)

                reqs.any? { |r| r.satisfied_by?(latest_allowable_version) }
              rescue Gem::Requirement::BadRequirementError
                false
              end
            end
          release&.version
        end

        sig { params(dep: Dependabot::Dependency).returns(T::Boolean) }
        def git_dependency?(dep)
          # ignored_version/raise_on_ignored are irrelevant.
          GitCommitChecker
            .new(dependency: dep, credentials: credentials)
            .git_dependency?
        end

        sig { returns(T::Array[PeerDependencyConflict]) }
        def newly_broken_peer_reqs_on_dep
          relevant_unmet_peer_dependencies
            .select { |dep| dep.requirement_name == dependency.name }
        end

        sig { returns(T::Array[PeerDependencyConflict]) }
        def newly_broken_peer_reqs_from_dep
          relevant_unmet_peer_dependencies
            .select { |dep| dep.requiring_dep_name == dependency.name }
        end

        sig do
          params(
            lockfiles: T::Array[Dependabot::DependencyFile],
            path: String
          ).returns(T::Array[Dependabot::DependencyFile])
        end
        def lockfiles_for_path(lockfiles:, path:)
          lockfiles.select do |lockfile|
            File.dirname(lockfile.name) == File.dirname(path)
          end
        end

        sig do
          params(
            path: String,
            version: T.nilable(T.any(String, Gem::Version))
          ).returns(T::Array[PeerDependencyConflict])
        end
        def run_checker(path:, version:)
          yarn_lockfiles = lockfiles_for_path(lockfiles: dependency_files_builder.yarn_locks, path: path)
          return run_yarn_checker(path: path, version: version, lockfile: yarn_lockfiles.first) if yarn_lockfiles.any?

          pnpm_lockfiles = lockfiles_for_path(lockfiles: dependency_files_builder.pnpm_locks, path: path)
          return run_pnpm_checker(path: path, version: version) if pnpm_lockfiles.any?

          npm_lockfiles = lockfiles_for_path(lockfiles: dependency_files_builder.package_locks, path: path)
          return run_npm_checker(path: path, version: version) if npm_lockfiles.any?

          root_yarn_lock = dependency_files_builder.root_yarn_lock
          return run_yarn_checker(path: path, version: version, lockfile: root_yarn_lock) if root_yarn_lock

          root_pnpm_lock = dependency_files_builder.root_pnpm_lock
          return run_pnpm_checker(path: path, version: version) if root_pnpm_lock

          run_npm_checker(path: path, version: version)
        rescue SharedHelpers::HelperSubprocessFailed => e
          if trust_downgrade_error?(e)
            Dependabot.logger.warn(
              "pnpm trust downgrade detected in run_checker; version will be skipped"
            )
            @pnpm_block_reason = TRUST_DOWNGRADE
            return []
          end

          return [] if release_age_block_detected?(e)

          handle_peer_dependency_errors(e.message)
        end

        sig do
          params(
            path: String,
            version: T.nilable(T.any(String, Gem::Version)),
            lockfile: T.nilable(Dependabot::DependencyFile)
          ).returns(T::Array[PeerDependencyConflict])
        end
        def run_yarn_checker(path:, version:, lockfile:)
          return run_yarn_berry_checker(path: path, version: version) if Helpers.yarn_berry?(lockfile)

          run_yarn_classic_checker(path: path, version: version)
        end

        sig do
          params(
            path: String,
            version: T.nilable(T.any(String, Gem::Version))
          ).returns(T::Array[PeerDependencyConflict])
        end
        def run_pnpm_checker(path:, version:)
          gate = pnpm_release_age_gate(version)
          SharedHelpers.with_git_configured(credentials: credentials) do
            Dir.chdir(path) do
              output = gate.run_command_under_release_age_gate(
                "update #{dependency.name}@#{version} --lockfile-only",
                "update <dependency_name>@<version> --lockfile-only"
              ).to_s
              if PNPM_PEER_DEP_ERROR_REGEX.match?(output)
                raise SharedHelpers::HelperSubprocessFailed.new(
                  message: output,
                  error_context: {}
                )
              end

              if output.include?(PNPM_V11_PEER_DEP_CHECK_HINT)
                Helpers.run_pnpm_command("--filter . peers check", fingerprint: "--filter . peers check")
              end
            end
          end
          []
        end

        # The probe runs under the lockfile updater's release-age gate, so a version is judged the way the update
        # will judge it: with the Dependabot cooldown and the repository's own window combined, the security
        # bypass, and the handling of lockfile entries that fail verification. One gate is kept per window.
        sig do
          params(version: T.nilable(T.any(String, Gem::Version))).returns(FileUpdater::PnpmLockfileUpdater)
        end
        def pnpm_release_age_gate(version)
          days = probe_cooldown_days(version)
          @pnpm_release_age_gates ||= T.let(
            {},
            T.nilable(T::Hash[T.nilable(Integer), FileUpdater::PnpmLockfileUpdater])
          )
          @pnpm_release_age_gates[days] ||= FileUpdater::PnpmLockfileUpdater.new(
            dependencies: [dependency],
            dependency_files: dependency_files,
            repo_contents_path: repo_contents_path,
            credentials: credentials,
            security_updates_only: @security_updates_only,
            release_age_days: days
          )
        end

        # The window the update checker applied when it selected `version`, calculated from the same current
        # version, so the probe cannot be stricter than selection was.
        sig { params(version: T.nilable(T.any(String, Gem::Version))).returns(T.nilable(Integer)) }
        def probe_cooldown_days(version)
          return if @security_updates_only || version.nil?

          cooldown = update_cooldown
          return if Dependabot::UpdateCheckers::CooldownCalculation.skip_cooldown?(cooldown, dependency.name)

          candidate = version_class.new(version.to_s)
          current = dependency.numeric_version
          return if current && candidate <= current

          days = Dependabot::UpdateCheckers::CooldownCalculation.cooldown_days_for(T.must(cooldown), current, candidate)
          days.positive? ? days : nil
        end

        sig do
          params(
            path: String,
            version: T.nilable(T.any(String, Gem::Version))
          ).returns(T::Array[PeerDependencyConflict])
        end
        def run_yarn_berry_checker(path:, version:)
          # This method mimics calling a native helper in order to comply with the caller's expectations
          # Specifically we add the dependency at the specified updated version
          # then check the output of the add command for Peer Dependency errors (Denoted by YN0060)
          # If we find peer dependency issues, we raise HelperSubprocessFailed as
          # the native helpers do.
          SharedHelpers.with_git_configured(credentials: credentials) do
            Dir.chdir(path) do
              output = Helpers.run_yarn_command(
                "add #{dependency.name}@#{version} #{Helpers.yarn_berry_args}".strip
              )
              if output.include?("YN0060")
                raise SharedHelpers::HelperSubprocessFailed.new(
                  message: output,
                  error_context: {}
                )
              end
            end
          end
          []
        end

        sig do
          params(
            path: String,
            version: T.nilable(T.any(String, Gem::Version))
          ).returns(T::Array[PeerDependencyConflict])
        end
        def run_yarn_classic_checker(path:, version:)
          SharedHelpers.with_git_configured(credentials: credentials) do
            Dir.chdir(path) do
              SharedHelpers.run_helper_subprocess(
                command: NativeHelpers.helper_path,
                function: "yarn:checkPeerDependencies",
                args: [
                  Dir.pwd,
                  dependency.name,
                  version,
                  requirements_for_path(dependency.requirements, path)
                ]
              )
            end
          end
          []
        end

        sig do
          params(
            path: String,
            version: T.nilable(T.any(String, Gem::Version))
          ).returns(T::Array[PeerDependencyConflict])
        end
        def run_npm_checker(path:, version:)
          SharedHelpers.with_git_configured(credentials: credentials) do
            Dir.chdir(path) do
              package_lock = dependency_files_builder.package_locks.find do |f|
                # Find the lockfile that's in the current directory
                f.name == [path, "package-lock.json"].join("/").sub(%r{\A.?\/}, "")
              end

              return run_npm8_checker(version: version) if Dependabot::NpmAndYarn::Helpers.parse_npm8?(package_lock)

              SharedHelpers.run_helper_subprocess(
                command: NativeHelpers.helper_path,
                function: "npm6:checkPeerDependencies",
                args: [
                  Dir.pwd,
                  dependency.name,
                  version,
                  requirements_for_path(dependency.requirements, path),
                  top_level_dependencies.map(&:to_h)
                ]
              )
            end
          end
          []
        end

        sig do
          params(
            version: T.nilable(T.any(String, Gem::Version))
          ).returns(T::Array[PeerDependencyConflict])
        end
        def run_npm8_checker(version:)
          cmd_args = [
            "install",
            version_install_arg(version: version),
            "--package-lock-only",
            "--dry-run=true",
            "--ignore-scripts",
            *Helpers.npm_allow_flags(dependency_files)
          ]
          cmd = cmd_args.join(" ")
          output = Helpers.run_npm_command(cmd)
          if output.match?(NPM8_PEER_DEP_ERROR_REGEX)
            error_context = { command: cmd, process_exit_value: 1 }
            raise SharedHelpers::HelperSubprocessFailed.new(message: output, error_context: error_context)
          end
          []
        rescue SharedHelpers::HelperSubprocessFailed => e
          raise if e.message.match?(NPM8_PEER_DEP_ERROR_REGEX)

          []
        end

        sig do
          params(
            version: T.nilable(T.any(String, Gem::Version))
          ).returns(String)
        end
        def version_install_arg(version:)
          git_source = dependency.requirements.find { |req| req.source_string("type") == "git" }

          if git_source
            "#{dependency.name}@#{git_source.source_string('url')}##{version}"
          else
            "#{dependency.name}@#{version}"
          end
        end

        sig do
          params(
            requirements: T::Array[Dependabot::DependencyRequirement],
            path: String
          ).returns(T::Array[Dependabot::DependencyRequirement])
        end
        def requirements_for_path(requirements, path)
          return requirements if path.to_s == "."

          requirements.filter_map do |r|
            file = r.file
            next unless file&.start_with?("#{path}/")

            Dependabot::DependencyRequirement.create(r.merge(file: file.gsub(/^#{Regexp.quote("#{path}/")}/, "")))
          end
        end

        # Top level dependencies are required in the peer dep checker
        # to fetch the manifests for all top level deps which may contain
        # "peerDependency" requirements
        sig { returns(T::Array[Dependabot::Dependency]) }
        def top_level_dependencies
          return @top_level_dependencies if @top_level_dependencies

          @top_level_dependencies = NpmAndYarn::FileParser.new(
            dependency_files: dependency_files,
            source: nil,
            credentials: credentials
          ).parse.select(&:top_level?)
          @top_level_dependencies
        end

        sig { returns(T::Array[String]) }
        def paths_requiring_update_check
          return @paths_requiring_update_check if @paths_requiring_update_check

          @paths_requiring_update_check =
            DependencyFilesFilterer.new(
              dependency_files: dependency_files,
              updated_dependencies: [dependency]
            ).paths_requiring_update_check
          @paths_requiring_update_check
        end

        sig { returns(DependencyFilesBuilder) }
        def dependency_files_builder
          return @dependency_files_builder if @dependency_files_builder

          @dependency_files_builder =
            DependencyFilesBuilder.new(
              dependency: dependency,
              dependency_files: dependency_files,
              credentials: credentials
            )
          @dependency_files_builder
        end

        sig { params(dep: Dependabot::Dependency).returns(T.nilable(T.any(String, Gem::Version))) }
        def version_for_dependency(dep)
          return version_class.new(dep.version) if dep.version && version_class.correct?(dep.version)

          dep.requirements.filter_map(&:requirement_string)
             .reject { |req_string| req_string.start_with?("<") }
             .select { |req_string| req_string.match?(version_regex) }
             .map { |req_string| req_string.match(version_regex) }
             .select { |version| version_class.correct?(version.to_s) }
             .map { |version| version_class.new(version.to_s) }
             .max
        end

        sig { returns(T.class_of(Dependabot::Version)) }
        def version_class
          dependency.version_class
        end

        sig { returns(T.class_of(Dependabot::Requirement)) }
        def requirement_class
          dependency.requirement_class
        end

        sig { returns(String) }
        def version_regex
          Dependabot::NpmAndYarn::Version::VERSION_PATTERN
        end
      end
    end
  end
end
