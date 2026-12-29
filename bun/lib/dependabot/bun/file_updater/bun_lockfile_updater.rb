# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/bun/helpers"
require "dependabot/bun/package/registry_finder"
require "dependabot/bun/registry_parser"
require "dependabot/package/npm_package_json"
require "dependabot/shared_helpers"

module Dependabot
  module Bun
    class FileUpdater < Dependabot::FileUpdaters::Base
      # The update checker passes the fix that it selected on in the metadata of each dependency:
      #
      # - bun_security_dependency: the vulnerable package that the update is for
      # - bun_security_versions: every version of that package that Bun should lock
      # - bun_intermediate_versions: the same for an indirect package that has to change as well
      # - bun_refreshed: the packages to update within their ranges, after the declared ones
      # - bun_direct_version: the version to lock for a direct dependency that didn't need an audit
      class BunLockfileUpdater
        extend T::Sig

        require_relative "npmrc_builder"
        require_relative "package_json_updater"

        sig do
          params(
            dependencies: T::Array[Dependabot::Dependency],
            dependency_files: T::Array[Dependabot::DependencyFile],
            repo_contents_path: T.nilable(String),
            credentials: T::Array[Dependabot::Credential],
            security_updates_only: T::Boolean,
            lockfile_only: T::Boolean
          )
            .void
        end
        def initialize(
          dependencies:,
          dependency_files:,
          repo_contents_path:,
          credentials:,
          security_updates_only: false,
          lockfile_only: false
        )
          @dependencies = T.let(dependencies.reject(&:informational_only?), T::Array[Dependabot::Dependency])
          @dependency_files = dependency_files
          @repo_contents_path = repo_contents_path
          @credentials = credentials
          @lockfile_only = lockfile_only
          # A full install can keep a copy that the checker's lockfile-only run dropped, so always resolve
          # a security update like the checker.
          @options = T.let(
            security_updates_only ? [Helpers::ANY_RELEASE_AGE, Helpers::LOCKFILE_ONLY] : [], T::Array[String]
          )
        end

        sig { params(bun_lock: Dependabot::DependencyFile).returns(String) }
        def updated_bun_lock_content(bun_lock)
          @updated_bun_lock_content ||= T.let({}, T.nilable(T::Hash[String, String]))
          return T.must(@updated_bun_lock_content[bun_lock.name]) if @updated_bun_lock_content[bun_lock.name]

          new_content = run_bun_update(bun_lock: bun_lock)
          verify_security_updates(bun_lock, new_content)
          @updated_bun_lock_content[bun_lock.name] = new_content
        rescue SharedHelpers::HelperSubprocessFailed => e
          handle_bun_lock_updater_error(e, bun_lock)
        end

        private

        # The updater resolves packages again after the checker has selected a fix.
        # Fail closed if a registry or manifest change altered the audited versions.
        sig { params(lockfile: DependencyFile, content: String).void }
        def verify_security_updates(lockfile, content)
          audited = audited_versions
          direct = dependencies.select { |dep| dep.metadata_string(:bun_direct_version) }
          return if audited.empty? && direct.empty?

          resolved = lockfile.dup
          resolved.content = content
          lock = FileParser::BunLock.new(resolved)
          changed = audited.reject { |name, versions| lock.versions(name) == versions }.map(&:first)
          # Without an audit, other workspaces can keep the previous version of a direct dependency.
          changed += direct.reject { |dep| lock.versions(dep.name).include?(dep.version) }.map(&:name)
          return if changed.empty?

          raise DependencyFileNotResolvable, "The resolved versions of #{changed.first} differ from the selected fix"
        end

        # Every version of the vulnerable packages, and of those that bring them in, after the audited fixes.
        sig { returns(T::Array[[String, T::Array[String]]]) }
        def audited_versions
          dependencies.flat_map do |dep|
            [
              [dep.metadata_string(:bun_security_dependency), dep.metadata_string_array(:bun_security_versions)],
              [dep.name, dep.metadata_string_array(:bun_intermediate_versions)]
            ].filter_map { |name, versions| [name, versions] if name && versions }
          end
        end

        sig { returns(T::Array[Dependabot::Dependency]) }
        attr_reader :dependencies

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        attr_reader :dependency_files

        sig { returns(T.nilable(String)) }
        attr_reader :repo_contents_path

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        ERR_PATTERNS = T.let(
          {
            /get .* 404/i => Dependabot::DependencyNotFound,
            /installfailed cloning repository/i => Dependabot::DependencyNotFound,
            /file:.* failed to resolve/i => Dependabot::DependencyNotFound,
            /no version matching/i => Dependabot::DependencyFileNotResolvable,
            /failed to resolve/i => Dependabot::DependencyFileNotResolvable
          }.freeze,
          T::Hash[Regexp, Dependabot::DependabotError]
        )

        # A registry rejected the request for a package or its tarball. bun prints
        # `error: failed to download <name>@<version>: <status> <reason>` with the tarball URL on the next line, or
        # `error: GET <url> - <status>` when the request for the package metadata fails.
        DOWNLOAD_FAILED =
          %r{error: failed to download (?<spec>\S+): (?<status>\d{3})[^\n]*(?:\n[[:space:]]*(?<url>https?://\S+))?}
        REQUEST_FAILED = %r{error: GET (?<url>https?://\S+) - (?<status>\d{3})\b}
        ACCESS_DENIED_STATUSES = %w(401 403).freeze
        NOT_FOUND_STATUS = "404"

        # A workspace that bun.lock or package.json refers to is not part of the checkout
        WORKSPACE_NOT_ON_DISK =
          /
            error:\s(?:the\sroot\spackage|workspace\s"[^"]+")\s
            depends\son\sworkspace\s"(?<name>[^"]+)"\s\((?<path>[^)]*)\),\s
            which\sis\slisted\sin\sbun\.lock\sbut\snot\son\sdisk
          /x
        WORKSPACE_NOT_FOUND = /error: Workspace not found "(?<path>[^"]+)"/
        WORKSPACE_FILTER_UNMATCHED = /error: No workspace packages matched the filter "(?<path>[^"]+)"/

        # An earlier update dropped the package, or left it to a workspace that declares it itself.
        NOTHING_TO_REFRESH = /error: "[^"]+" is not (?:in bun\.lock|a dependency of this workspace)/

        sig { params(bun_lock: Dependabot::DependencyFile).returns(String) }
        def run_bun_update(bun_lock:)
          SharedHelpers.in_a_temporary_repo_directory(base_dir, repo_contents_path) do
            write_dependency_files(bun_lock)
            File.write(".npmrc", npmrc_content(bun_lock))

            SharedHelpers.with_git_configured(credentials: credentials) do
              run_bun_updater(bun_lock)
              update_indirect_dependencies
              write_final_package_json_files

              run_bun_install(@options)
              # A resolved lockfile doesn't prove that Bun can download the packages.
              run_bun_install([Helpers::ANY_RELEASE_AGE]) if @options.any? && !@lockfile_only

              File.read(bun_lock.name)
            end
          end
        end

        # Grouped updates share one checkout, which can still hold the result of
        # an earlier run, such as a fix that the update checker rejected.
        sig { params(bun_lock: Dependabot::DependencyFile).void }
        def write_dependency_files(bun_lock)
          File.write(bun_lock.name, bun_lock.content)
          package_files.each do |file|
            FileUtils.mkdir_p(File.dirname(file.name))
            pinned = dependencies.reduce(T.must(file.content)) do |content, dep|
              OverridesUpdater.new(dependency: dep, path: file.path).pinned_content(content)
            end
            File.write(file.name, pinned)
          end
        end

        sig { params(bun_lock: Dependabot::DependencyFile).void }
        def run_bun_updater(bun_lock)
          dependency_updates_by_target(bun_lock).each do |workspace_name, deps|
            dependency_updates = deps.map { |d| "#{d.name}@#{d.version}" }

            command = T.let(["install", *dependency_updates], T::Array[String])
            command += ["--filter", workspace_name] if workspace_name
            flags = ["--save-text-lockfile", "--ignore-scripts", *@options]

            Helpers.run_bun_command(
              command + flags,
              fingerprint: "install <dependency_updates> #{flags.join(' ')}"
            )
          end
        end

        # Bun keeps a locked version that a changed parent still accepts, so
        # refresh the indirect dependencies after installing the direct ones.
        sig { void }
        def update_indirect_dependencies
          names = dependencies.flat_map { |dep| dep.metadata_string_array(:bun_refreshed) || [] }
          names |= dependencies.reject(&:top_level?).map(&:name)
          # Bun 1.4 can fail, or drop packages, when it updates a package together with one of its peers.
          names.each do |name|
            # Bun also rewrites the manifest of the directory it runs in. Stay in
            # the job's own, since nothing restores that of an ancestor.
            Helpers.update_subdependency(name, options: @options)
          rescue SharedHelpers::HelperSubprocessFailed => e
            raise unless e.message.match?(NOTHING_TO_REFRESH)
          end
        end

        # Maps each install target (nil for the repo root, or a workspace
        # path) to the dependencies that need installing there. A dependency
        # declared in multiple manifests must be installed in each one, since
        # Bun merges same-name declarations into a single Dependency.
        sig do
          params(bun_lock: Dependabot::DependencyFile)
            .returns(T::Hash[T.nilable(String), T::Array[Dependabot::Dependency]])
        end
        def dependency_updates_by_target(bun_lock)
          dependencies
            .select(&:top_level?)
            .flat_map { |dependency| install_targets_for(dependency, bun_lock).map { |target| [target, dependency] } }
            .group_by { |target, _dependency| target }
            .transform_values { |pairs| pairs.map { |_target, dependency| dependency } }
        end

        # Returns every install target (nil for the job's package.json, or a
        # workspace path) that declares +dependency+. Falls back to an
        # unfiltered install if it isn't declared anywhere.
        sig do
          params(dependency: Dependabot::Dependency, bun_lock: Dependabot::DependencyFile)
            .returns(T::Array[T.nilable(String)])
        end
        def install_targets_for(dependency, bun_lock)
          root = root_package_json

          declaring_files = package_files.select { |file| file != root && package_json_declares?(file, dependency) }
          reachable, unreachable = declaring_files.partition { |file| within_lockfile_root?(file, bun_lock) }
          workspace_targets = reachable.map { |file| workspace_filter(file) }.uniq

          return [nil, *workspace_targets] if !root || package_json_declares?(root, dependency)
          return workspace_targets if workspace_targets.any?

          # An unfiltered install would add the dependency to the job's
          # package.json instead, and the final install would then drop it.
          raise_unreachable_manifests(dependency, unreachable, bun_lock) if unreachable.any?

          [nil]
        end

        # Bun only selects --filter targets among the workspaces of the
        # lockfile's root, so a manifest outside the directory of +bun_lock+
        # (e.g. a "file:../packages/a" dependency) can't be targeted. Both
        # names are relative to the job directory, and the lockfile may be in
        # a parent of it (e.g. "../bun.lock").
        sig { params(file: Dependabot::DependencyFile, bun_lock: Dependabot::DependencyFile).returns(T::Boolean) }
        def within_lockfile_root?(file, bun_lock)
          lockfile_root = Pathname.new(File.dirname(bun_lock.name)).cleanpath
          manifest_dir = Pathname.new(File.dirname(file.name)).cleanpath
          relative = manifest_dir.relative_path_from(lockfile_root).to_s

          relative != ".." && !relative.start_with?("../")
        end

        sig do
          params(
            dependency: Dependabot::Dependency,
            files: T::Array[Dependabot::DependencyFile],
            bun_lock: Dependabot::DependencyFile
          ).returns(T.noreturn)
        end
        def raise_unreachable_manifests(dependency, files, bun_lock)
          raise Dependabot::DependencyFileNotResolvable,
                "#{dependency.name} is only declared in #{files.map(&:path).join(', ')}, which is outside the " \
                "workspace root of #{bun_lock.path}. Bun can only update dependencies declared in the lockfile's " \
                "workspaces."
        end

        # Path-based --filter target for the workspace at +file+, relative to
        # the job directory bun runs in (e.g. "./packages/app", or
        # "./../packages/app" for a parent lockfile). Bun's --filter also
        # accepts a package's declared "name", but names can contain glob
        # metacharacters that would match unrelated workspaces, so a path is
        # used instead.
        sig { params(file: Dependabot::DependencyFile).returns(String) }
        def workspace_filter(file)
          unless Dependabot::Package::NpmPackageJson.from_file(file).name
            raise Dependabot::DependencyFileNotParseable.new(
              file.path,
              "#{file.name} must declare a \"name\" to be targeted for a workspace-scoped update"
            )
          end

          "./#{File.dirname(file.name)}"
        end

        sig do
          params(package_json_file: Dependabot::DependencyFile, dependency: Dependabot::Dependency)
            .returns(T::Boolean)
        end
        def package_json_declares?(package_json_file, dependency)
          declared = T.let(false, T::Boolean)
          Dependabot::Package::NpmPackageJson.from_file(package_json_file).each_dependency do |name, requirement, _type|
            declared ||= name == dependency.name && updates_declaration?(dependency, package_json_file, requirement)
          end
          declared
        end

        # A security update can leave out some of the manifests that declare a package. The requirement
        # of a catalog belongs to the root manifest, but the update installs it where it is used.
        sig do
          params(dependency: Dependabot::Dependency, file: Dependabot::DependencyFile, requirement: String)
            .returns(T::Boolean)
        end
        def updates_declaration?(dependency, file, requirement)
          return true unless dependency.metadata_string(:bun_security_dependency)

          catalog = FileParser.catalog_name(requirement)
          dependency.requirements.any? do |req|
            req.metadata_string("catalog") == catalog && (catalog || req.file == file.name)
          end
        end

        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def root_package_json
          package_files.find { |f| f.name == "package.json" }
        end

        sig { params(options: T::Array[String]).void }
        def run_bun_install(options)
          Helpers.run_bun_command(
            ["install --save-text-lockfile --ignore-scripts", *options].join(" ")
          )
        end

        sig { params(lockfile: Dependabot::DependencyFile).returns(T::Array[Dependabot::Dependency]) }
        def lockfile_dependencies(lockfile)
          @lockfile_dependencies ||= T.let({}, T.nilable(T::Hash[String, T::Array[Dependabot::Dependency]]))
          @lockfile_dependencies[lockfile.name] ||=
            Bun::FileParser.new(
              dependency_files: [lockfile, *package_files],
              source: nil,
              credentials: credentials
            ).parse
        end

        sig { params(error: Dependabot::DependabotError, bun_lock: Dependabot::DependencyFile).returns(T.noreturn) }
        def handle_bun_lock_updater_error(error, bun_lock)
          error_message = error.message

          raise_registry_error(error_message)
          raise_workspace_error(error_message, bun_lock)

          ERR_PATTERNS.each do |pattern, error_class|
            raise error_class, error_message if error_message.match?(pattern)
          end

          raise error
        end

        # Reports the first registry failure bun printed that the repository has to resolve: access that was denied,
        # or a tarball the registry does not have. A failure with any other status is skipped, so it cannot hide a
        # later one that can be classified, and is left to the generic handling when there is none.
        sig { params(error_message: String).void }
        def raise_registry_error(error_message)
          registry_failures(error_message).each do |failure|
            status = failure[:status]
            url = failure[:url]

            if ACCESS_DENIED_STATUSES.include?(status) && url
              raise Dependabot::PrivateSourceAuthenticationFailure, registry_origin(url)
            end

            next unless status == NOT_FOUND_STATUS && failure.names.include?("spec")

            raise Dependabot::DependencyNotFound, package_name_from(T.must(failure[:spec]))
          end
        end

        # Every registry failure in the output, in the order bun printed them
        sig { params(error_message: String).returns(T::Array[MatchData]) }
        def registry_failures(error_message)
          [DOWNLOAD_FAILED, REQUEST_FAILED]
            .flat_map { |pattern| error_message.to_enum(:scan, pattern).map { T.must(Regexp.last_match) } }
            .sort_by { |match| match.begin(0) }
        end

        sig { params(error_message: String, bun_lock: Dependabot::DependencyFile).void }
        def raise_workspace_error(error_message, bun_lock)
          if (match = error_message.match(WORKSPACE_NOT_ON_DISK))
            raise Dependabot::DependencyFileNotResolvable,
                  "#{bun_lock.path} lists the workspace \"#{match[:name]}\" (#{match[:path]}), " \
                  "but it is not part of the repository. Every workspace in the lockfile must be present."
          end

          if (match = error_message.match(WORKSPACE_FILTER_UNMATCHED))
            raise Dependabot::DependencyFileNotResolvable,
                  "No workspace in #{bun_lock.path} matches \"#{match[:path]}\". " \
                  "Every package.json being updated must be a workspace of the lockfile's root package.json."
          end

          return unless (match = error_message.match(WORKSPACE_NOT_FOUND))

          raise Dependabot::DependencyFileNotResolvable,
                "package.json lists the workspace \"#{match[:path]}\", but it does not exist in the repository."
        end

        # The scheme, host and any non-default port of the URL, so the error names the registry and not a single
        # tarball. A registry on another port is a different endpoint.
        sig { params(url: String).returns(String) }
        def registry_origin(url)
          uri = URI.parse(url)
          default_port = T.cast(uri.default_port, T.nilable(Integer))
          port = ":#{uri.port}" if uri.port && uri.port != default_port
          "#{uri.scheme}://#{uri.host}#{port}"
        rescue URI::InvalidURIError
          url
        end

        # "@scope/name@1.2.3" and "name@1.2.3" both end in the version
        sig { params(spec: String).returns(String) }
        def package_name_from(spec)
          spec.sub(/@[^@]*\z/, "")
        end

        sig { void }
        def write_final_package_json_files
          package_files.each do |file|
            path = file.name
            FileUtils.mkdir_p(Pathname.new(path).dirname)
            File.write(path, updated_package_json_content(file))
          end
        end

        sig { params(bun_lock: Dependabot::DependencyFile).returns(String) }
        def npmrc_content(bun_lock)
          NpmrcBuilder.new(
            credentials: credentials,
            dependency_files: dependency_files,
            dependencies: lockfile_dependencies(bun_lock)
          ).npmrc_content
        end

        sig { params(file: Dependabot::DependencyFile).returns(String) }
        def updated_package_json_content(file)
          @updated_package_json_content ||= T.let({}, T.nilable(T::Hash[String, String]))
          @updated_package_json_content[file.name] ||=
            T.must(
              PackageJsonUpdater.new(
                package_json: file,
                dependencies: dependencies
              ).updated_package_json.content
            )
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def package_files
          @package_files ||= T.let(
            dependency_files.select { |f| f.name.end_with?("package.json") },
            T.nilable(T::Array[Dependabot::DependencyFile])
          )
        end

        sig { returns(String) }
        def base_dir
          T.must(dependency_files.first).directory
        end

        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def npmrc_file
          dependency_files.find { |f| f.name == ".npmrc" }
        end

        sig { params(message: String).returns(String) }
        def sanitize_message(message)
          message.gsub(/"|\[|\]|\}|\{/, "")
        end
      end
    end
  end
end
