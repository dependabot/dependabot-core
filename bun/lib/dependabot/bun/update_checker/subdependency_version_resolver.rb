# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/dependency"
require "dependabot/errors"
require "dependabot/logger"
require "dependabot/bun/file_parser"
require "dependabot/bun/helpers"
require "dependabot/bun/native_helpers"
require "dependabot/bun/sub_dependency_files_filterer"
require "dependabot/bun/update_checker"
require "dependabot/bun/update_checker/dependency_files_builder"
require "dependabot/bun/version"
require "dependabot/shared_helpers"

module Dependabot
  module Bun
    class UpdateChecker
      class SubdependencyVersionResolver
        extend T::Sig

        sig { returns(T.nilable(T::Array[String])) }
        attr_reader :resolved_versions

        sig { returns(Dependency) }
        attr_reader :dependency

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        attr_reader :dependency_files

        sig { returns(T::Array[String]) }
        attr_reader :ignored_versions

        sig { returns(T.nilable(T.any(String, Gem::Version))) }
        attr_reader :latest_allowable_version

        sig { returns(T.nilable(String)) }
        attr_reader :repo_contents_path

        sig do
          params(
            dependency: Dependency,
            credentials: T::Array[Dependabot::Credential],
            dependency_files: T::Array[Dependabot::DependencyFile],
            ignored_versions: T::Array[String],
            latest_allowable_version: T.nilable(T.any(String, Gem::Version)),
            repo_contents_path: T.nilable(String),
            security_advisories: T::Array[SecurityAdvisory]
          ).void
        end
        def initialize(
          dependency:,
          credentials:,
          dependency_files:,
          ignored_versions:,
          latest_allowable_version:,
          repo_contents_path:,
          security_advisories: []
        )
          @resolved_versions = T.let(nil, T.nilable(T::Array[String]))
          @security_advisories = security_advisories
          @dependency = dependency
          @credentials = credentials
          @dependency_files = dependency_files
          @ignored_versions = ignored_versions
          @latest_allowable_version = latest_allowable_version
          @repo_contents_path = repo_contents_path
        end

        sig { returns(T.nilable(T.any(String, Gem::Version))) }
        def latest_resolvable_version
          raise "Not a subdependency!" if dependency.requirements.any?
          return if bundled_dependency?

          base_dir = T.must(dependency_files.first).directory
          SharedHelpers.in_a_temporary_repo_directory(base_dir, repo_contents_path) do
            dependency_files_builder.write_temporary_dependency_files

            updated_lockfiles = filtered_lockfiles.map do |lockfile|
              updated_content = update_subdependency_in_lockfile(lockfile)
              updated_lockfile = lockfile.dup
              updated_lockfile.content = updated_content
              return nil unless valid_replacements?(lockfile, updated_lockfile)

              updated_lockfile
            end

            version_from_updated_lockfiles(updated_lockfiles)
          end
        rescue SharedHelpers::HelperSubprocessFailed
          # TODO: Move error handling logic from the FileUpdater to this class

          # Return nil (no update possible) if an unknown error occurred
          nil
        end

        private

        sig { params(lockfile: Dependabot::DependencyFile).returns(String) }
        def update_subdependency_in_lockfile(lockfile)
          lockfile_name = Pathname.new(lockfile.name).basename.to_s
          path = Pathname.new(lockfile.name).dirname.to_s

          updated_files = if lockfile.name.end_with?("bun.lock")
                            run_bun_updater(path, lockfile_name)
                          else
                            raise "Unsupported lockfile type: #{lockfile.name}"
                          end

          updated_files.fetch(lockfile_name)
        end

        sig { params(updated_lockfiles: T::Array[Dependabot::DependencyFile]).returns(T.nilable(Gem::Version)) }
        def version_from_updated_lockfiles(updated_lockfiles)
          updated_files = dependency_files -
                          dependency_files_builder.lockfiles +
                          updated_lockfiles

          updated = Bun::FileParser.new(
            dependency_files: updated_files,
            source: nil,
            credentials: credentials
          ).parse.find { |d| d.name == dependency.name }
          return unless updated&.version
          return if still_vulnerable?(updated)

          @resolved_versions = updated.all_versions.compact.uniq.sort
          version_class.new(@replacement_version || updated.version)
        end

        # A newer version within the parent range can still be vulnerable.
        # Let the checker try a parent upgrade if any copy remains affected.
        sig { params(updated: Dependency).returns(T::Boolean) }
        def still_vulnerable?(updated)
          return false if @security_advisories.empty?

          updated.all_versions.any? do |version|
            !version_class.correct?(version) ||
              @security_advisories.any? { |advisory| advisory.vulnerable?(version_class.new(version)) }
          end
        end

        sig { params(original: DependencyFile, updated: DependencyFile).returns(T::Boolean) }
        def valid_replacements?(original, updated)
          return true if @security_advisories.empty?

          ignored = ignored_versions.flat_map { |range| Bun::Requirement.requirements_array(range) }
          before = FileParser::BunLock.new(original)
          after = FileParser::BunLock.new(updated)
          resolution = VulnerabilityAuditor::Resolution.new(dependency, before, ignored)
          return false if resolution.invalid_replacement?(after)

          # The parser can pick a lower, unaffected release from another branch.
          @replacement_version = T.let(resolution.replacement_version(after), T.nilable(String))
          true
        end

        sig { params(path: String, lockfile_name: String).returns(T::Hash[String, String]) }
        def run_bun_updater(path, lockfile_name)
          SharedHelpers.with_git_configured(credentials: credentials) do
            options = @security_advisories.any? ? [Helpers::ANY_RELEASE_AGE, Helpers::LOCKFILE_ONLY] : []
            # Bun also moves what the manifest in its directory declares. Run in a workspace member's own
            # directory, like the file updater, to end up with the same lockfile.
            directory = path.start_with?("..") ? "." : path
            Dir.chdir(directory) { Helpers.update_subdependency(dependency.name, options: options) }
            { lockfile_name => File.read(File.join(path, lockfile_name)) }
          end
        end

        sig { returns(T.class_of(Dependabot::Version)) }
        def version_class
          dependency.version_class
        end

        sig { returns(Dependabot::Dependency) }
        def updated_dependency
          Dependabot::Dependency.new(
            name: dependency.name,
            version: T.cast(latest_allowable_version, T.nilable(T.any(String, Dependabot::Version))),
            previous_version: dependency.version,
            requirements: [],
            package_manager: dependency.package_manager
          )
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def filtered_lockfiles
          @filtered_lockfiles ||= T.let(
            SubDependencyFilesFilterer.new(
              dependency_files: dependency_files,
              updated_dependencies: [updated_dependency]
            ).files_requiring_update,
            T.nilable(T::Array[Dependabot::DependencyFile])
          )
        end

        sig { returns(Dependabot::Bun::UpdateChecker::DependencyFilesBuilder) }
        def dependency_files_builder
          @dependency_files_builder ||= T.let(
            DependencyFilesBuilder.new(
              dependency: dependency,
              dependency_files: dependency_files,
              credentials: credentials
            ),
            T.nilable(Dependabot::Bun::UpdateChecker::DependencyFilesBuilder)
          )
        end

        # TODO: We should try and fix this by updating the parent that's not
        # bundled. For this case: `chokidar > fsevents > node-pre-gyp > tar` we
        # would need to update `fsevents`
        #
        # We shouldn't update bundled sub-dependencies as they have been bundled
        # into the release at an exact version by a parent using
        # `bundledDependencies`.
        #
        # For example, fsevents < 2 bundles node-pre-gyp meaning all it's
        # sub-dependencies get bundled into the release tarball at publish time
        # so you always get the same sub-dependency versions if you re-install a
        # specific version of fsevents.
        #
        # Updating the sub-dependency by deleting the entry works but it gets
        # removed from the bundled set of dependencies and moved top level
        # resulting in a bunch of package duplication which is pretty confusing.
        sig { returns(T::Boolean) }
        def bundled_dependency?
          dependency.subdependency_metadata
                    &.any? { |h| h.fetch(:npm_bundled, false) } ||
            false
        end
      end
    end
  end
end
