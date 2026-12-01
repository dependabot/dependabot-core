# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "dependabot/errors"
require "dependabot/experiments"
require "dependabot/logger"
require "dependabot/file_fetchers"
require "dependabot/file_fetchers/base"
require "dependabot/file_filtering"
require "dependabot/npm_and_yarn/helpers"
require "dependabot/npm_and_yarn/package_manager"
require "dependabot/npm_and_yarn/file_parser"
require "dependabot/npm_and_yarn/file_parser/lockfile_parser"
require "dependabot/npm_and_yarn/file_updater/npmrc_builder"

module Dependabot
  module NpmAndYarn
    class FileFetcher < Dependabot::FileFetchers::Base # rubocop:disable Metrics/ClassLength
      extend T::Sig
      extend T::Helpers

      require_relative "file_fetcher/path_dependency_builder"

      # Npm always prefixes file paths in the lockfile "version" with "file:"
      # even when a naked path is used (e.g. "../dep")
      NPM_PATH_DEPENDENCY_STARTS = T.let(%w(file:).freeze, [String])
      # "link:" is only supported by Yarn but is interchangeable with "file:"
      # when it specifies a path. Only include Yarn "link:"'s that start with a
      # path and ignore symlinked package names that have been registered with
      # "yarn link", e.g. "link:react"
      PATH_DEPENDENCY_STARTS = T.let(
        %w(file: link:. link:/ link:~/ / ./ ../ ~/).freeze,
        [String, String, String, String, String, String, String, String]
      )
      PATH_DEPENDENCY_CLEAN_REGEX = /^file:|^link:/
      TARBALL_PATH_REGEX = /.\.(?:tgz|tar\.gz|tar)\z/i
      DEFAULT_NPM_REGISTRY = "https://registry.npmjs.org"
      BUN_LOCKFILE_NAME = "bun.lock"
      INSTALLED_MANIFEST_DEPENDENCY_TYPES = %w(dependencies devDependencies optionalDependencies).freeze
      MANIFEST_BUNDLE_FIELDS = %w(bundleDependencies bundledDependencies).freeze
      # Manifest fields npm (lockfile v2+) copies into the root and workspace `packages` entries.
      LOCKFILE_MANIFEST_SNAPSHOT_FIELDS = %w(
        dependencies devDependencies optionalDependencies peerDependencies peerDependenciesMeta
      ).freeze

      sig { override.params(filenames: T::Array[String]).returns(T::Boolean) }
      def self.required_files_in?(filenames)
        filenames.include?("package.json")
      end

      sig { override.returns(String) }
      def self.required_files_message
        "Repo must contain a package.json."
      end

      # Overridden to pull any yarn data or plugins which may be stored with Git LFS.
      sig { override.returns(String) }
      def clone_repo_contents
        return @git_lfs_cloned_repo_contents_path unless @git_lfs_cloned_repo_contents_path.nil?

        @git_lfs_cloned_repo_contents_path ||= T.let(super, T.nilable(String))
        begin
          SharedHelpers.with_git_configured(credentials: credentials) do
            Dir.chdir(@git_lfs_cloned_repo_contents_path) do
              cache_dir = Helpers.fetch_yarnrc_yml_value("cacheFolder", "./.yarn/cache")
              SharedHelpers.run_shell_command("git lfs pull --include .yarn,#{cache_dir}")
            end
            @git_lfs_cloned_repo_contents_path
          end
        rescue StandardError
          @git_lfs_cloned_repo_contents_path
        end
      end

      sig { override.returns(T.nilable(T::Hash[Symbol, T.untyped])) }
      def ecosystem_versions
        Helpers.dependency_files = node_runtime_files
        package_managers = {}

        package_managers["npm"] = npm_version if npm_version
        package_managers["yarn"] = yarn_version if yarn_version
        package_managers["pnpm"] = pnpm_version if pnpm_version
        package_managers["unknown"] = 1 if package_managers.empty?

        {
          package_managers: package_managers
        }
      end

      sig { override.returns(T::Array[DependencyFile]) }
      def fetch_files # rubocop:disable Metrics/AbcSize, Metrics/PerceivedComplexity
        Helpers.dependency_files = node_runtime_files
        raise_if_bun_lock_misconfigured_as_npm!

        fetched_files = node_runtime_files.dup
        fetched_files << T.must(npmrc) if npmrc && !scope_overrides_npmrc?
        fetched_files += npm_files if npm_version
        fetched_files += yarn_files if yarn_version
        fetched_files += pnpm_files if pnpm_version
        fetched_files += lerna_files
        fetched_files += workspace_package_jsons
        fetched_files += path_dependencies(fetched_files)

        # When no package manager version is detected at all (no lockfile, no
        # packageManager, no engines) AND no committed .npmrc exists, the
        # inferred_npmrc path inside npm_files is never reached. Try generating
        # an .npmrc from scope credentials, or reject if no config is available.
        # Skip for yarn/pnpm-only projects where npm isn't the relevant manager.
        if no_package_manager_detected? && npmrc.nil?
          generated = inferred_npmrc
          fetched_files << generated if generated
          reject_if_private_registry_without_config! unless generated
        end

        # Filter excluded files from final collection
        filtered_files = fetched_files.uniq.reject do |file|
          !@exclude_paths.empty? && Dependabot::FileFiltering.exclude_path?(file.name, @exclude_paths)
        end

        filtered_files
      end

      private

      sig { returns(T::Array[DependencyFile]) }
      def node_runtime_files
        @node_runtime_files ||= T.let(
          [package_json, *%w(.nvmrc .node-version).filter_map { |name| fetch_support_file(name) }]
            .reject { |file| Dependabot::FileFiltering.exclude_path?(file.name, @exclude_paths) },
          T.nilable(T::Array[DependencyFile])
        )
      end

      sig { returns(T::Array[DependencyFile]) }
      def npm_files
        fetched_npm_files = []
        fetched_npm_files << package_lock if package_lock && !skip_package_lock?
        fetched_npm_files << shrinkwrap if shrinkwrap
        fetched_npm_files << inferred_npmrc if inferred_npmrc
        fetched_npm_files
      end

      sig { returns(T::Array[DependencyFile]) }
      def yarn_files
        fetched_yarn_files = []
        fetched_yarn_files << yarn_lock if yarn_lock
        fetched_yarn_files << yarnrc if yarnrc
        fetched_yarn_files << yarnrc_yml if yarnrc_yml
        create_yarn_cache
        fetched_yarn_files
      end

      sig { returns(T::Array[DependencyFile]) }
      def pnpm_files
        fetched_pnpm_files = []
        fetched_pnpm_files << pnpm_lock if pnpm_lock && !skip_pnpm_lock?
        fetched_pnpm_files << pnpm_workspace_yaml if pnpm_workspace_yaml
        fetched_pnpm_files += pnpm_workspace_package_jsons
        fetched_pnpm_files
      end

      sig { returns(T::Array[DependencyFile]) }
      def lerna_files
        fetched_lerna_files = []
        fetched_lerna_files << lerna_json if lerna_json
        fetched_lerna_files += lerna_packages
        fetched_lerna_files
      end

      # Generates or infers an .npmrc file for the project.
      # Priority order:
      #   1. If credentials have `scope` → generate from credentials (authoritative, overrides everything)
      #   2. If no `scope` AND `.npmrc` in repo → return nil (committed file handled upstream)
      #   3. If no `scope` AND no `.npmrc` → try lockfile inference (transitional)
      #   4. If nothing works → return nil

      # rubocop:disable Metrics/AbcSize
      # rubocop:disable Metrics/PerceivedComplexity
      # rubocop:disable Metrics/CyclomaticComplexity
      # rubocop:disable Metrics/MethodLength
      sig { returns(T.nilable(DependencyFile)) }
      def inferred_npmrc # rubocop:disable Metrics/PerceivedComplexity
        return @inferred_npmrc if defined?(@inferred_npmrc)

        if Dependabot::Experiments.enabled?(:enable_npmrc_credential_generation) && credentials_have_scope?
          npmrc_from_credentials = generate_npmrc_from_credentials
          if npmrc_from_credentials
            Dependabot.logger.warn("Generated .npmrc from credential scope configuration (overrides committed .npmrc)")
            return @inferred_npmrc ||= T.let(npmrc_from_credentials, T.nilable(DependencyFile))
          end
        end

        unless npmrc.nil? && package_lock
          # If .npmrc exists in the repo, it handles things — no rejection needed.
          # If no .npmrc AND no lockfile, we can't infer, so check for rejection.
          reject_if_private_registry_without_config! if npmrc.nil?
          return @inferred_npmrc ||= T.let(nil, T.nilable(DependencyFile))
        end

        known_registries = []
        FileParser::JsonLock.new(T.must(package_lock)).legacy_dependencies.each do |dependency_name, details|
          uri = details.registry_uri(DEFAULT_NPM_REGISTRY)
          next unless uri

          next unless uri.scheme && uri.host

          known_registry = "#{uri.scheme}://#{uri.host}"
          path = uri.path

          next unless path

          index = path.index(dependency_name)
          if index
            registry_base_path = T.must(path[0...index]).delete_suffix("/")
            known_registry << registry_base_path
          end

          known_registries << known_registry
        end

        if known_registries.uniq.length == 1 && known_registries.first != DEFAULT_NPM_REGISTRY
          Dependabot.logger.info("Inferred global NPM registry is: #{known_registries.first}")
          return @inferred_npmrc ||= Dependabot::DependencyFile.new(
            name: ".npmrc",
            content: "registry=#{known_registries.first}"
          )
        end

        # Lockfile inference failed — fall back to replaces-base credential generation
        if Dependabot::Experiments.enabled?(:enable_npmrc_credential_generation)
          npmrc_from_credentials = generate_npmrc_from_credentials
          if npmrc_from_credentials
            Dependabot.logger.info("Generated .npmrc from credential replaces-base configuration")
            return @inferred_npmrc ||= npmrc_from_credentials
          end
        end

        # Phase 3: Reject updates when private registries exist but no config is resolvable
        reject_if_private_registry_without_config!

        @inferred_npmrc ||= nil
      end
      # rubocop:enable Metrics/MethodLength
      # rubocop:enable Metrics/CyclomaticComplexity
      # rubocop:enable Metrics/AbcSize
      # rubocop:enable Metrics/PerceivedComplexity

      sig { returns(T.nilable(DependencyFile)) }
      def generate_npmrc_from_credentials
        content = NpmAndYarn::FileUpdater::NpmrcBuilder.npmrc_content_from_credentials(wrapped_credentials)
        return unless content

        policy_lines = NpmAndYarn::FileUpdater::NpmrcBuilder.policy_lines(npmrc&.content)

        Dependabot::DependencyFile.new(
          name: ".npmrc",
          content: [content, *policy_lines].reject(&:empty?).join("\n"),
          directory: directory
        )
      end

      sig { void }
      def reject_if_private_registry_without_config! # rubocop:disable Metrics/PerceivedComplexity
        return unless Dependabot::Experiments.enabled?(:enable_npmrc_credential_generation)
        return if credentials_have_scope?
        return if wrapped_credentials.any?(&:replaces_base?)

        private_registry_creds = wrapped_credentials.select do |cred|
          next false unless cred["type"] == "npm_registry"

          registry = cred["registry"]
          next false if registry.nil?

          # Normalize: strip scheme to compare against CENTRAL_REGISTRIES (bare hostnames)
          normalized = registry.sub(%r{^https?://}, "")
          !NpmAndYarn::FileUpdater::NpmrcBuilder::CENTRAL_REGISTRIES.include?(normalized)
        end
        return if private_registry_creds.empty?
        # The project doesn't need the private registry (e.g. an org-wide one) if its
        # lockfile resolves every package from a public registry.
        return if lockfile_resolves_only_from_public_registries?

        registry = private_registry_creds.first&.fetch("registry", nil) || "unknown"
        raise Dependabot::PrivateRegistryConfigNotFound, registry
      end

      # Only trusts an in-sync npm lockfile v2+; anything it can't verify keeps the error.
      sig { returns(T::Boolean) }
      def lockfile_resolves_only_from_public_registries?
        return false if npm_lockfile_may_not_cover_project?

        # npm uses npm-shrinkwrap.json over package-lock.json when both exist.
        lockfile = shrinkwrap || package_lock
        return false unless lockfile

        packages = FileParser::JsonLock.new(lockfile).parsed.package_entries
        return false unless lockfile_in_sync_with_manifests?(lockfile, packages)

        hosts = lockfile_registry_hosts(packages)
        return false if hosts.nil? || hosts.empty?

        hosts.all? { |host| NpmAndYarn::FileUpdater::NpmrcBuilder::CENTRAL_REGISTRIES.include?(host) }
      rescue Dependabot::DependencyFileNotParseable, JSON::ParserError
        false
      end

      # Other lockfiles, and Lerna packages outside npm workspaces, may resolve from the private
      # registry. npm doesn't record `overrides` in the lockfile, so it can't show they're applied.
      sig { returns(T::Boolean) }
      def npm_lockfile_may_not_cover_project?
        return true if yarn_lock || pnpm_lock || bun_lock
        return true unless [nil, {}].include?(parsed_package_json["overrides"])

        workspace_files = workspace_package_jsons.map(&:name)
        lerna_packages.any? { |file| !workspace_files.include?(file.name) }
      end

      # Lockfile v2+ copies each manifest's requirements into its `packages` entry. Lockfile v1
      # doesn't, and a local package outside the workspaces (e.g. a `file:` directory) has a
      # manifest that isn't compared, so neither shows whether the lockfile is stale.
      sig { params(lockfile: DependencyFile, packages: T::Hash[String, FileParser::JsonLock::Record]).returns(T::Boolean) }
      def lockfile_in_sync_with_manifests?(lockfile, packages)
        return false if packages.empty?

        locked_manifests = JSON.parse(T.must(lockfile.content)).fetch("packages")
        manifests = ([package_json] + workspace_package_jsons).to_h do |manifest|
          dir = Pathname.new(manifest.name).dirname.cleanpath.to_s
          [dir == "." ? "" : dir, manifest]
        end
        local_package_keys = packages.keys.reject { |key| key.include?("node_modules/") }
        return false unless local_package_keys.all? { |key| manifests.key?(key) }

        manifests.all? { |key, manifest| manifest_locked?(manifest, key, locked_manifests[key], packages) }
      end

      sig do
        params(
          manifest: DependencyFile,
          key: String,
          locked: T.untyped,
          packages: T::Hash[String, FileParser::JsonLock::Record]
        ).returns(T::Boolean)
      end
      def manifest_locked?(manifest, key, locked, packages)
        manifest_json = JSON.parse(T.must(manifest.content))
        return false unless locked.is_a?(Hash) && manifest_json.is_a?(Hash)
        # npm downloads a manifest's own bundled dependencies, yet marks them `inBundle` like
        # the ones that ship inside a package tarball.
        return false if MANIFEST_BUNDLE_FIELDS.any? { |field| manifest_json.key?(field) }

        return false unless workspace_identity_locked?(manifest_json, key, locked, packages)

        LOCKFILE_MANIFEST_SNAPSHOT_FIELDS.all? { |field| (manifest_json[field] || {}) == (locked[field] || {}) } &&
          manifest_dependencies_installed?(manifest_json, key, packages)
      end

      # A dependency on a workspace resolves to it only while its name and version match, so a
      # renamed or re-versioned workspace may now be fetched from a registry. npm omits `name`
      # from the snapshot when it matches the directory name.
      sig do
        params(
          manifest_json: T::Hash[String, T.untyped],
          key: String,
          locked: T::Hash[String, T.untyped],
          packages: T::Hash[String, FileParser::JsonLock::Record]
        ).returns(T::Boolean)
      end
      def workspace_identity_locked?(manifest_json, key, locked, packages)
        return true if key.empty?

        name = manifest_json["name"]
        return false unless name.is_a?(String) && name == locked.fetch("name", File.basename(key))
        return false unless manifest_json["version"] == locked["version"]

        link = packages["node_modules/#{name}"]
        !link.nil? && link.link? && link.resolved == key
      end

      # npm installs a manifest's dependencies in its own node_modules or hoists them to the root.
      sig do
        params(
          manifest_json: T::Hash[String, T.untyped],
          key: String,
          packages: T::Hash[String, FileParser::JsonLock::Record]
        ).returns(T::Boolean)
      end
      def manifest_dependencies_installed?(manifest_json, key, packages)
        prefix = key.empty? ? "" : "#{key}/"
        installed_dependency_names(manifest_json).all? do |name|
          packages.key?("node_modules/#{name}") || packages.key?("#{prefix}node_modules/#{name}")
        end
      end

      sig { params(manifest_json: T::Hash[String, T.untyped]).returns(T::Array[String]) }
      def installed_dependency_names(manifest_json)
        names = INSTALLED_MANIFEST_DEPENDENCY_TYPES.flat_map { |type| object_keys(manifest_json[type]) }
        peer_meta = manifest_json["peerDependenciesMeta"]
        optional_peers = object_keys(peer_meta).select do |name|
          peer_meta[name].is_a?(Hash) && peer_meta[name]["optional"]
        end

        names + (object_keys(manifest_json["peerDependencies"]) - optional_peers)
      end

      sig { params(value: T.untyped).returns(T::Array[String]) }
      def object_keys(value)
        value.is_a?(Hash) ? value.keys : []
      end

      # Returns the host of every remote package's `resolved` URL, or nil if a remote package has
      # no HTTP(S) `resolved` URL (e.g. a git source, or `resolved` was omitted).
      sig { params(packages: T::Hash[String, FileParser::JsonLock::Record]).returns(T.nilable(T::Array[String])) }
      def lockfile_registry_hosts(packages)
        hosts = T.let([], T::Array[String])

        packages.each do |key, entry|
          next if local_lockfile_entry?(key, entry)

          uri = entry.registry_uri("")
          host = uri&.host
          return nil unless uri.is_a?(URI::HTTP) && host && !host.empty?

          hosts << host.downcase
        end

        hosts.uniq
      end

      # Root, workspace and other linked local directories, packages bundled inside a tarball and
      # local `file:` tarballs aren't fetched from a registry. A `file:` directory copied in with
      # `--install-links` isn't exempt, as its manifest isn't compared with the lockfile.
      sig { params(key: String, entry: FileParser::JsonLock::Record).returns(T::Boolean) }
      def local_lockfile_entry?(key, entry)
        return true unless key.include?("node_modules/")
        return true if entry.link? || entry.in_bundle?

        resolved = entry.resolved.to_s
        resolved.start_with?("file:") && TARBALL_PATH_REGEX.match?(resolved.delete_prefix("file:"))
      end

      sig { returns(T::Boolean) }
      def credentials_have_scope?
        wrapped_credentials.any? { |cred| cred["type"] == "npm_registry" && cred.scope&.any? }
      end

      # file_fetcher_command.rb may pass raw Hashes as credentials at runtime.
      # Wrap them in Credential objects so we can use .scope and .replaces_base? safely.
      # Credential#initialize destructively removes "scope"/"replaces-base" keys, so we .dup first.
      sig { returns(T::Array[Dependabot::Credential]) }
      def wrapped_credentials
        @wrapped_credentials ||= T.let(
          credentials.map { |cred| ensure_credential(cred) },
          T.nilable(T::Array[Dependabot::Credential])
        )
      end

      sig do
        params(cred: T.any(Dependabot::Credential, T::Hash[String, T.untyped]))
          .returns(Dependabot::Credential)
      end
      def ensure_credential(cred)
        return cred if cred.is_a?(Dependabot::Credential)

        Dependabot::Credential.new(cred.dup)
      end

      sig { returns(T::Boolean) }
      def scope_overrides_npmrc?
        Dependabot::Experiments.enabled?(:enable_npmrc_credential_generation) && credentials_have_scope?
      end

      sig { returns(T::Boolean) }
      def no_package_manager_detected?
        !npm_version && !yarn_version && !pnpm_version
      end

      # Without this check, a bun-managed project misconfigured as "npm" would silently get a
      # PR that bumps package.json without updating bun.lock (dependabot-core#14223).
      sig { void }
      def raise_if_bun_lock_misconfigured_as_npm!
        return unless no_package_manager_detected?
        return unless bun_lock

        raise Dependabot::MisconfiguredTooling.new(
          "Bun",
          "This project has a `#{BUN_LOCKFILE_NAME}` file but no `package-lock.json`, `yarn.lock` or " \
          "`pnpm-lock.yaml`, which means it is managed by Bun. Dependabot's `npm_and_yarn` ecosystem " \
          "cannot update `#{BUN_LOCKFILE_NAME}`. Set `package-ecosystem: \"bun\"` in your dependabot.yml " \
          "for this directory so Dependabot can update this project's dependencies correctly."
        )
      end

      sig { returns(T.nilable(DependencyFile)) }
      def bun_lock
        return @bun_lock if defined?(@bun_lock)

        @bun_lock ||= T.let(fetch_file_if_present(BUN_LOCKFILE_NAME), T.nilable(DependencyFile))
      end

      sig { returns(T.nilable(T.any(Integer, String))) }
      def npm_version
        @npm_version ||= T.let(package_manager_helper.setup(NpmPackageManager::NAME), T.nilable(T.any(Integer, String)))
      end

      sig { returns(T.nilable(T.any(Integer, String))) }
      def yarn_version
        @yarn_version ||= T.let(
          package_manager_helper.setup(YarnPackageManager::NAME),
          T.nilable(T.any(Integer, String))
        )
      end

      sig { returns(T.nilable(T.any(Integer, String))) }
      def pnpm_version
        @pnpm_version ||= T.let(
          package_manager_helper.setup(PNPMPackageManager::NAME),
          T.nilable(T.any(Integer, String))
        )
      end

      sig { returns(PackageManagerHelper) }
      def package_manager_helper
        @package_manager_helper ||= T.let(
          PackageManagerHelper.new(
            Dependabot::Package::NpmPackageManagerConfig.from_package_json(parsed_package_json),
            lockfiles,
            registry_config_files,
            credentials
          ),
          T.nilable(PackageManagerHelper)
        )
      end

      sig { returns(T::Hash[Symbol, T.nilable(Dependabot::DependencyFile)]) }
      def lockfiles
        {
          npm: shrinkwrap || package_lock,
          yarn: yarn_lock,
          pnpm: pnpm_lock
        }
      end

      # Returns the .npmrc, and .yarnrc files for the repository.
      # @return [Hash{Symbol => Dependabot::DependencyFile}]
      sig { returns(T::Hash[Symbol, T.nilable(Dependabot::DependencyFile)]) }
      def registry_config_files
        {
          npmrc: npmrc,
          yarnrc: yarnrc,
          yarnrc_yml: yarnrc_yml
        }
      end

      sig { returns(DependencyFile) }
      def package_json
        @package_json ||= T.let(fetch_file_from_host(MANIFEST_FILENAME), T.nilable(DependencyFile))
      end

      sig { returns(T.nilable(DependencyFile)) }
      def package_lock
        return @package_lock if defined?(@package_lock)

        @package_lock ||= T.let(fetch_file_if_present(NpmPackageManager::LOCKFILE_NAME), T.nilable(DependencyFile))
      end

      sig { returns(T.nilable(DependencyFile)) }
      def yarn_lock
        return @yarn_lock if defined?(@yarn_lock)

        @yarn_lock ||= T.let(fetch_file_if_present(YarnPackageManager::LOCKFILE_NAME), T.nilable(DependencyFile))
      end

      sig { returns(T.nilable(DependencyFile)) }
      def pnpm_lock
        return @pnpm_lock if defined?(@pnpm_lock)

        @pnpm_lock ||= T.let(fetch_file_if_present(PNPMPackageManager::LOCKFILE_NAME), T.nilable(DependencyFile))

        return @pnpm_lock if @pnpm_lock || directory == "/"

        @pnpm_lock = fetch_file_from_parent_directories(PNPMPackageManager::LOCKFILE_NAME)
      end

      sig { returns(T.nilable(DependencyFile)) }
      def shrinkwrap
        return @shrinkwrap if defined?(@shrinkwrap)

        @shrinkwrap ||= T.let(
          fetch_file_if_present(
            NpmPackageManager::SHRINKWRAP_LOCKFILE_NAME
          ),
          T.nilable(DependencyFile)
        )
      end

      sig { returns(T.nilable(DependencyFile)) }
      def npmrc
        return @npmrc if defined?(@npmrc)

        @npmrc ||= T.let(fetch_support_file(NpmPackageManager::RC_FILENAME), T.nilable(DependencyFile))

        return @npmrc if @npmrc || directory == "/"

        @npmrc = fetch_file_from_parent_directories(NpmPackageManager::RC_FILENAME)
      end

      sig { returns(T.nilable(DependencyFile)) }
      def yarnrc
        return @yarnrc if defined?(@yarnrc)

        @yarnrc ||= T.let(fetch_support_file(YarnPackageManager::RC_FILENAME), T.nilable(DependencyFile))

        return @yarnrc if @yarnrc || directory == "/"

        @yarnrc = fetch_file_from_parent_directories(YarnPackageManager::RC_FILENAME)
      end

      sig { returns(T.nilable(DependencyFile)) }
      def yarnrc_yml
        @yarnrc_yml ||= T.let(fetch_support_file(YarnPackageManager::RC_YML_FILENAME), T.nilable(DependencyFile))
      end

      sig { returns(T.nilable(DependencyFile)) }
      def pnpm_workspace_yaml
        return @pnpm_workspace_yaml if defined?(@pnpm_workspace_yaml)

        @pnpm_workspace_yaml = T.let(
          fetch_file_if_present(PNPMPackageManager::PNPM_WS_YML_FILENAME),
          T.nilable(DependencyFile)
        )

        # Only fetch from parent directories if the file wasn't found initially
        @pnpm_workspace_yaml ||= fetch_file_from_parent_directories(PNPMPackageManager::PNPM_WS_YML_FILENAME)
      end

      sig { returns(T.nilable(DependencyFile)) }
      def lerna_json
        return @lerna_json if defined?(@lerna_json)

        @lerna_json = T.let(fetch_support_file(LERNA_JSON_FILENAME), T.nilable(DependencyFile))
      end

      sig { returns(T::Array[DependencyFile]) }
      def workspace_package_jsons
        @workspace_package_jsons ||= T.let(fetch_workspace_package_jsons, T.nilable(T::Array[DependencyFile]))
      end

      sig { returns(T::Array[DependencyFile]) }
      def lerna_packages
        @lerna_packages ||= T.let(fetch_lerna_packages, T.nilable(T::Array[DependencyFile]))
      end

      sig { returns(T::Array[DependencyFile]) }
      def pnpm_workspace_package_jsons
        @pnpm_workspace_package_jsons ||= T.let(fetch_pnpm_workspace_package_jsons, T.nilable(T::Array[DependencyFile]))
      end

      # rubocop:disable Metrics/PerceivedComplexity
      # rubocop:disable Metrics/MethodLength
      sig { params(fetched_files: T::Array[DependencyFile]).returns(T::Array[DependencyFile]) }
      def path_dependencies(fetched_files) # rubocop:disable Metrics/AbcSize
        package_json_files = T.let([], T::Array[DependencyFile])
        unfetchable_deps = T.let([], T::Array[[String, String]])

        path_dependency_details(fetched_files).each do |name, path|
          # This happens with relative paths in the package-lock. Skipping it since it results
          # in /package.json which is outside of the project directory.
          next if path == "file:"

          path = path.gsub(PATH_DEPENDENCY_CLEAN_REGEX, "")
          raise PathDependenciesNotReachable, "#{name} at #{path}" if path.start_with?("/")

          filename = path
          # NPM/Yarn support loading path dependencies from tarballs:
          # https://docs.npmjs.com/cli/pack.html
          filename = File.join(filename, MANIFEST_FILENAME) unless filename.end_with?(".tgz", ".tar", ".tar.gz")
          cleaned_name = Pathname.new(filename).cleanpath.to_path
          next if fetched_files.map(&:name).include?(cleaned_name)

          # Skip excluded path dependencies
          if !@exclude_paths.empty? && Dependabot::FileFiltering.exclude_path?(cleaned_name, @exclude_paths)
            Dependabot.logger.warn(
              "Skipping excluded path dependency '#{cleaned_name}' for package '#{name}'. " \
              "This file is excluded by exclude_paths configuration: #{@exclude_paths}"
            )
            next
          end

          if dependency_ignored?(name)
            Dependabot.logger.info(
              "Ignored local path dependency '#{cleaned_name}' for package '#{name}' as it matches the ignore list."
            )
            next
          end

          begin
            file = fetch_file_from_host(filename, fetch_submodules: true)
            package_json_files << file
          rescue Dependabot::DependencyFileNotFound
            # Unfetchable tarballs should not be re-fetched as a package
            unfetchable_deps << [name, path] unless path.end_with?(".tgz", ".tar", ".tar.gz")
          end
        end

        package_json_files += build_unfetchable_deps(unfetchable_deps)

        if package_json_files.any?
          package_json_files +=
            path_dependencies(fetched_files + package_json_files)
        end

        package_json_files.tap { |fs| fs.each { |f| f.support_file = true } }
      end
      # rubocop:enable Metrics/PerceivedComplexity
      # rubocop:enable Metrics/MethodLength

      sig { params(fetched_files: T::Array[DependencyFile]).returns(T::Array[[String, String]]) }
      def path_dependency_details(fetched_files)
        package_json_path_deps = T.let([], T::Array[[String, String]])

        fetched_files.each do |file|
          package_json_path_deps +=
            path_dependency_details_from_manifest(file)
        end

        package_lock_path_deps = path_dependency_details_from_npm_lockfile(
          parsed_package_lock
        )
        shrinkwrap_path_deps = path_dependency_details_from_npm_lockfile(
          parsed_shrinkwrap
        )

        [
          *package_json_path_deps,
          *package_lock_path_deps,
          *shrinkwrap_path_deps
        ].uniq
      end

      # rubocop:disable Metrics/PerceivedComplexity
      # rubocop:disable Metrics/AbcSize
      sig { params(file: DependencyFile).returns(T::Array[[String, String]]) }
      def path_dependency_details_from_manifest(file)
        return [] unless file.name.end_with?(MANIFEST_FILENAME)

        current_dir = file.name.rpartition("/").first
        current_dir = nil if current_dir == ""

        current_depth = File.join(directory, file.name).split("/").count { |path| !path.empty? }
        path_to_directory = "../" * current_depth

        dep_types = FileParser::DEPENDENCY_TYPES
        parsed_manifest = JSON.parse(T.must(file.content))
        dependency_objects = parsed_manifest.values_at(*dep_types).compact
        # Fetch yarn "file:" path "resolutions" so the lockfile can be resolved
        resolution_objects = parsed_manifest.values_at("resolutions").compact
        manifest_objects = dependency_objects + resolution_objects

        raise Dependabot::DependencyFileNotParseable, file.path unless manifest_objects.all?(Hash)

        resolution_deps = resolution_objects.flat_map(&:to_a)
                                            .map do |path, value|
          # skip dependencies that contain invalid values
          # such as inline comments, null, etc.

          unless value.is_a?(String)
            Dependabot.logger.warn(
              "File fetcher: Skipping dependency \"#{path}\" " \
              "with value: \"#{value}\""
            )

            next
          end

          convert_dependency_path_to_name(path, value)
        end

        path_starts = PATH_DEPENDENCY_STARTS
        (dependency_objects.flat_map(&:to_a) + resolution_deps)
          .select { |_, v| v.is_a?(String) && v.start_with?(*path_starts) }
          .map do |name, path|
            path = path.gsub(PATH_DEPENDENCY_CLEAN_REGEX, "")
            raise PathDependenciesNotReachable, "#{name} at #{path}" if path.start_with?("/", "#{path_to_directory}..")

            path = File.join(current_dir, path) unless current_dir.nil?
            [name, Pathname.new(path).cleanpath.to_path]
          end
      rescue JSON::ParserError
        raise Dependabot::DependencyFileNotParseable, file.path
      end
      # rubocop:enable Metrics/AbcSize
      # rubocop:enable Metrics/PerceivedComplexity

      sig { params(parsed_lockfile: T.untyped).returns(T::Array[[String, String]]) }
      def path_dependency_details_from_npm_lockfile(parsed_lockfile)
        path_starts = NPM_PATH_DEPENDENCY_STARTS
        parsed_lockfile.fetch("dependencies", []).to_a
                       .select { |_, v| v.is_a?(Hash) }
                       .select { |_, v| v.fetch("version", "").start_with?(*path_starts) }
                       .map { |k, v| [k, v.fetch("version")] }
      end

      # Re-write the glob name to the targeted dependency name (which is used
      # in the lockfile), for example "parent-package/**/sub-dep/target-dep" >
      # "target-dep"
      sig { params(path: String, value: String).returns([String, String]) }
      def convert_dependency_path_to_name(path, value)
        # Picking the last two parts that might include a scope
        parts = path.split("/").last(2)
        parts.shift if parts.count == 2 && !T.must(parts.first).start_with?("@")
        [parts.join("/"), value]
      end

      sig { returns(T::Array[DependencyFile]) }
      def fetch_workspace_package_jsons
        return [] unless parsed_package_json["workspaces"]

        workspace_paths(parsed_package_json["workspaces"]).filter_map do |workspace|
          fetch_package_json_if_present(workspace)
        end
      end

      sig { returns(T::Array[DependencyFile]) }
      def fetch_lerna_packages
        return [] unless parsed_lerna_json["packages"]

        workspace_paths(parsed_lerna_json["packages"]).flat_map do |workspace|
          fetch_lerna_packages_from_path(workspace)
        end.compact
      end

      sig { returns(T::Array[DependencyFile]) }
      def fetch_pnpm_workspace_package_jsons
        return [] unless parsed_pnpm_workspace_yaml["packages"]

        workspace_paths(parsed_pnpm_workspace_yaml["packages"]).filter_map do |workspace|
          fetch_package_json_if_present(workspace)
        end
      end

      sig { params(path: String).returns(T::Array[T.nilable(DependencyFile)]) }
      def fetch_lerna_packages_from_path(path)
        package_json = fetch_package_json_if_present(path)
        return [] unless package_json

        [package_json] + [
          fetch_file_if_present(File.join(path, NpmPackageManager::LOCKFILE_NAME)),
          fetch_file_if_present(File.join(path, YarnPackageManager::LOCKFILE_NAME)),
          fetch_file_if_present(File.join(path, NpmPackageManager::SHRINKWRAP_LOCKFILE_NAME))
        ]
      end

      sig { params(workspace_object: T.untyped).returns(T::Array[String]) }
      def workspace_paths(workspace_object)
        paths_array =
          if workspace_object.is_a?(Hash)
            workspace_object.values_at("packages", "nohoist").flatten.compact
          elsif workspace_object.is_a?(Array) then workspace_object
          else
            [] # Invalid lerna.json, which must not be in use
          end

        paths_array.flat_map { |path| recursive_find_directories(path) }
      end

      sig { params(glob: String).returns(T::Array[String]) }
      def find_directories(glob)
        return [glob] unless glob.include?("*") || yarn_ignored_glob(glob)

        unglobbed_path =
          glob.gsub(%r{^\./}, "").gsub(/!\([^)]*\)/, "*")
              .split("*")
              .first&.gsub(%r{(?<=/)[^/]*$}, "") || "."

        dir = directory.gsub(%r{(^/|/$)}, "")

        paths =
          repo_contents(dir: unglobbed_path, raise_errors: false)
          .select { |file| file.type == "dir" }
          .map { |f| f.path.gsub(%r{^/?#{Regexp.escape(dir)}/?}, "") }

        matching_paths(glob, paths)
      end

      sig { params(glob: String, paths: T::Array[String]).returns(T::Array[String]) }
      def matching_paths(glob, paths)
        ignored_glob = yarn_ignored_glob(glob)
        glob = glob.gsub(%r{^\./}, "").gsub(/!\([^)]*\)/, "*")
        glob = "#{glob}/*" if glob.end_with?("**")

        results = paths.select { |filename| File.fnmatch?(glob, filename, File::FNM_PATHNAME) }
        return results unless ignored_glob

        results.reject { |filename| File.fnmatch?(ignored_glob, filename, File::FNM_PATHNAME) }
      end

      sig { params(glob: String, prefix: String).returns(T::Array[String]) }
      def recursive_find_directories(glob, prefix = "")
        return [prefix + glob] unless glob.include?("*") || yarn_ignored_glob(glob)

        glob = glob.gsub(%r{^\./}, "")
        glob_parts = glob.split("/")

        current_glob = glob_parts.first
        paths = find_directories(prefix + T.must(current_glob))
        next_parts = current_glob == "**" ? glob_parts : glob_parts.drop(1)
        return paths if next_parts.empty?

        paths += paths.flat_map do |expanded_path|
          recursive_find_directories(next_parts.join("/"), "#{expanded_path}/")
        end

        matching_paths(prefix + glob, paths)
      end

      sig { params(workspace: String).returns(T.nilable(DependencyFile)) }
      def fetch_package_json_if_present(workspace)
        file = File.join(workspace, MANIFEST_FILENAME)

        # Skip excluded workspace packages
        if !@exclude_paths.empty? && Dependabot::FileFiltering.exclude_path?(file, @exclude_paths)
          Dependabot.logger.info(
            "Skipping excluded workspace package '#{file}' from workspace '#{workspace}'. " \
            "This file is excluded by exclude_paths configuration: #{@exclude_paths}"
          )
          return nil
        end

        begin
          fetch_file_from_host(file)
        rescue Dependabot::DependencyFileNotFound
          # Not all paths matched by a workspace glob may contain a package.json
          # file. Ignore if that's the case
          nil
        end
      end

      # The packages/!(not-this-package) syntax is unique to Yarn
      sig { params(glob: String).returns(T.any(String, FalseClass)) }
      def yarn_ignored_glob(glob)
        glob.match?(/!\([^)]*\)/) && glob.gsub(/(!\(([^)]*)\))/, '\2')
      end

      sig { returns(T.untyped) }
      def parsed_package_json
        parsed = JSON.parse(T.must(package_json.content))
        raise Dependabot::DependencyFileNotParseable, package_json.path unless parsed.is_a?(Hash)

        parsed
      rescue JSON::ParserError
        raise Dependabot::DependencyFileNotParseable, package_json.path
      end

      sig { returns(T.untyped) }
      def parsed_package_lock
        return {} unless package_lock

        JSON.parse(T.must(T.must(package_lock).content))
      rescue JSON::ParserError
        {}
      end

      sig { returns(T.untyped) }
      def parsed_shrinkwrap
        return {} unless shrinkwrap

        JSON.parse(T.must(T.must(shrinkwrap).content))
      rescue JSON::ParserError
        {}
      end

      sig { returns(T.untyped) }
      def parsed_pnpm_workspace_yaml
        return {} unless pnpm_workspace_yaml

        parsed = YAML.safe_load(T.must(T.must(pnpm_workspace_yaml).content), aliases: true)
        # A file with only comments (or a bare scalar) parses to something other than a mapping
        parsed.is_a?(Hash) ? parsed : {}
      rescue Psych::SyntaxError, Psych::BadAlias
        raise Dependabot::DependencyFileNotParseable, T.must(pnpm_workspace_yaml).path
      end

      sig { returns(T::Boolean) }
      def skip_package_lock?
        return false unless npmrc

        T.must(T.must(npmrc).content).match?(/^package-lock\s*=\s*false/)
      end

      sig { returns(T::Boolean) }
      def skip_pnpm_lock?
        return false unless npmrc

        T.must(T.must(npmrc).content).match?(/^lockfile\s*=\s*false/)
      end

      sig { params(unfetchable_deps: T::Array[[String, String]]).returns(T::Array[DependencyFile]) }
      def build_unfetchable_deps(unfetchable_deps)
        return [] unless package_lock || yarn_lock

        filtered_deps = unfetchable_deps.reject do |name, _path|
          # Skip ignored dependencies
          if dependency_ignored?(name)
            Dependabot.logger.info(
              "Ignored unfetchable path dependency '#{name}' as it matches the ignore list."
            )
            true
          else
            false
          end
        end

        filtered_deps.map do |name, path|
          PathDependencyBuilder.new(
            dependency_name: name,
            path: path,
            directory: directory,
            package_lock: package_lock,
            yarn_lock: yarn_lock
          ).dependency_file
        end
      end

      sig { returns(T.untyped) }
      def parsed_lerna_json
        return {} unless lerna_json

        JSON.parse(T.must(T.must(lerna_json).content))
      rescue JSON::ParserError
        raise Dependabot::DependencyFileNotParseable, T.must(lerna_json).path
      end

      sig { void }
      def create_yarn_cache
        if repo_contents_path.nil?
          Dependabot.logger.info("Repository contents path is nil")
        elsif Dir.exist?(T.must(repo_contents_path))
          project_path = File.join(T.must(repo_contents_path), directory)
          Dir.chdir(Dir.exist?(project_path) ? project_path : T.must(repo_contents_path)) do
            cache_dir = Helpers.fetch_yarnrc_yml_value("cacheFolder", "./.yarn/cache")
            FileUtils.mkdir_p(cache_dir)
          end
        else
          Dependabot.logger.info("Repository contents path does not exist")
        end
      end

      sig { params(filename: String).returns(T.nilable(DependencyFile)) }
      def fetch_file_with_support(filename)
        fetch_file_from_host(filename).tap { |f| f.support_file = true }
      rescue Dependabot::DependencyFileNotFound
        nil
      end

      sig { params(filename: String).returns(T.nilable(DependencyFile)) }
      def fetch_file_from_parent_directories(filename)
        (1..directory.split("/").count).each do |i|
          file = fetch_file_with_support(("../" * i) + filename)
          return file if file
        end
        nil
      end
    end
  end
end

Dependabot::FileFetchers
  .register(Dependabot::NpmAndYarn::ECOSYSTEM, Dependabot::NpmAndYarn::FileFetcher)
