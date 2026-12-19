# typed: strict
# frozen_string_literal: true

require "json"
require "yaml"
require "dependabot/dependency"
require "dependabot/file_parsers"
require "dependabot/file_parsers/base"
require "dependabot/shared_helpers"
require "dependabot/npm_and_yarn/pnpm_error_message"
require "dependabot/npm_and_yarn/constraint_helper"
require "dependabot/npm_and_yarn/registry_helper"
require "dependabot/npm_and_yarn/subprocess_error_context"
require "dependabot/npm_and_yarn/node_version_manager"
require "dependabot/experiments"
require "dependabot/package/release_cooldown_options"
require "dependabot/package/npm_package_json"
require "sorbet-runtime"

module Dependabot
  module NpmAndYarn
    module Helpers # rubocop:disable Metrics/ModuleLength
      extend T::Sig

      # Thread-local storage for dependency files and credentials
      # This allows automatic env variable injection without passing parameters everywhere
      class << self
        extend T::Sig

        sig { params(files: T.nilable(T::Array[Dependabot::DependencyFile])).void }
        def dependency_files=(files)
          Thread.current[:npm_and_yarn_dependency_files] = files
        end

        sig { returns(T.nilable(T::Array[Dependabot::DependencyFile])) }
        def dependency_files
          T.cast(Thread.current[:npm_and_yarn_dependency_files], T.nilable(T::Array[Dependabot::DependencyFile]))
        end

        sig { params(creds: T::Array[Dependabot::Credential]).void }
        def credentials=(creds)
          Thread.current[:npm_and_yarn_credentials] = creds
        end

        sig { returns(T.nilable(T::Array[Dependabot::Credential])) }
        def credentials
          T.cast(Thread.current[:npm_and_yarn_credentials], T.nilable(T::Array[Dependabot::Credential]))
        end

        sig { params(version: T.nilable(String)).void }
        def npm_version_selector=(version)
          Thread.current[:npm_and_yarn_npm_version_selector] = version
        end

        sig { returns(T.nilable(String)) }
        def npm_version_selector
          T.cast(Thread.current[:npm_and_yarn_npm_version_selector], T.nilable(String))
        end

        sig { params(directory: String, version: T.nilable(String)).void }
        def register_npm_version_selector(directory, version)
          npm_version_selectors[directory] = version
        end

        sig { params(directory: String).returns(T.nilable(String)) }
        def npm_version_selector_for(directory)
          npm_version_selectors[directory]
        end

        sig { params(files: T::Array[Dependabot::DependencyFile]).void }
        def activate_npm_version_selector(files)
          manifest = files.find { |file| file.name == "package.json" && !file.support_file }
          self.npm_version_selector = manifest && npm_version_selector_for(manifest.directory)
        end

        # A version a package manager printed for `-v`, reported with later failures of the same runnable name. It
        # is scoped to the working directory and project, since `yarnPath`, `packageManager` and Corepack can make
        # the same name run a different version elsewhere.
        sig { params(name: String, version: String).void }
        def register_package_manager_version(name, version)
          return unless SubprocessErrorContext.valid_version?(version)

          package_manager_versions[package_manager_version_key(name)] = version
        end

        sig { params(name: String).returns(T.nilable(String)) }
        def package_manager_version_for(name)
          package_manager_versions[package_manager_version_key(name)]
        end

        private

        sig { params(name: String).returns(T::Array[T.nilable(String)]) }
        def package_manager_version_key(name)
          manifest = dependency_files&.find { |file| file.name == "package.json" && !file.support_file }
          [Dir.pwd, manifest&.directory, name]
        end

        sig { returns(T::Hash[T::Array[T.nilable(String)], String]) }
        def package_manager_versions
          Thread.current[:npm_and_yarn_package_manager_versions] ||= {}
          T.cast(
            Thread.current[:npm_and_yarn_package_manager_versions],
            T::Hash[T::Array[T.nilable(String)], String]
          )
        end

        sig { returns(T::Hash[String, T.nilable(String)]) }
        def npm_version_selectors
          Thread.current[:npm_and_yarn_npm_version_selectors] ||= {}
          T.cast(
            Thread.current[:npm_and_yarn_npm_version_selectors],
            T::Hash[String, T.nilable(String)]
          )
        end
      end

      YARN_PATH_NOT_FOUND =
        /^.*(?<error>The "yarn-path" option has been set \(in [^)]+\), but the specified location doesn't exist)/

      # NPM Version Constants
      NPM_V12 = 12
      NPM_V11 = 11
      NPM_V10 = 10
      NPM_V9 = 9
      NPM_V8 = 8
      NPM_V6 = 6
      NPM_DEFAULT_VERSION = NPM_V12

      # Node.js ranges (inclusive minimum, exclusive maximum) supported by each npm major, newest first.
      # Taken from the `engines.node` field of each npm release line.
      NPM_NODE_SUPPORT = T.let(
        {
          NPM_V12 => [["22.22.2", "23"], ["24.15.0", "25"], ["26.0.0", nil]],
          NPM_V11 => [["20.17.0", "21"], ["22.9.0", nil]],
          NPM_V10 => [["18.17.0", "19"], ["20.5.0", nil]],
          NPM_V9 => [["14.17.0", "15"], ["16.13.0", "17"], ["18.0.0", nil]]
        }.freeze,
        T::Hash[Integer, T::Array[[String, T.nilable(String)]]]
      )

      # Minimum npm version that supports the `--min-release-age` CLI flag.
      NPM_MINIMUM_RELEASE_AGE_VERSION = "11.10.0"

      # Minimum npm version that defaults to blocking git and remote tarball dependencies.
      NPM_ALLOW_FLAGS_MIN_VERSION = "12.0.0"

      # PNPM Version Constants
      PNPM_V10 = 10
      PNPM_V9 = 9
      PNPM_V8 = 8
      PNPM_V7 = 7
      PNPM_V6 = 6
      PNPM_DEFAULT_VERSION = PNPM_V10
      PNPM_FALLBACK_VERSION = PNPM_V6

      # pnpm 12 only reads lockfileVersion 9.x, and pnpm 11 silently discards an older lockfile and re-resolves the
      # whole tree. When pnpm isn't pinned, a lockfile older than this is updated by the pnpm major that wrote it.
      PNPM_MIN_DEFAULT_LOCKFILE_VERSION = 9.0

      # YARN Version Constants
      YARN_V3 = 3
      YARN_V2 = 2
      YARN_V1 = 1
      YARN_4_MINIMUM_NODE_VERSION = Version.new("18.12.0")
      YARN_DEFAULT_VERSION = YARN_V3
      YARN_FALLBACK_VERSION = YARN_V1

      # corepack supported package managers
      SUPPORTED_COREPACK_PACKAGE_MANAGERS = %w(npm yarn pnpm).freeze
      COREPACK_SIGNATURE_METADATA_ERROR = "No compatible signature found in package metadata"

      # Commands whose output is recorded as the version for later subprocess error context.
      VERSION_COMMANDS = %w(-v --version).freeze

      # pnpm's `minimumReleaseAge` and yarn's `npmMinimalAgeGate` are expressed in
      # minutes, whereas dependabot.yml cooldown and npm's `min-release-age` use
      # days. Used to convert a cooldown floor (days) into the minutes those gates
      # expect.
      MINUTES_PER_DAY = 1440

      # Resolves the release-age gate value a lockfile updater should enforce for a
      # regular update, applying "highest precedence wins" between the Dependabot
      # cooldown floor and any explicit native gate the user configured (both given
      # in the same package-manager unit). Returns the value to pass on the CLI/env
      # (overriding the user's config) when the cooldown is longer, or nil to leave
      # the user's own (equal-or-longer) gate — or the absence of one — untouched.
      # A non-numeric user gate should be passed as Float::INFINITY so it is never
      # overridden. Security updates handle their own `=0` bypass and must not use
      # this method.
      sig do
        params(cooldown: T.nilable(Integer), user_gate: T.nilable(T.any(Integer, Float))).returns(T.nilable(Integer))
      end
      def self.higher_release_age_gate(cooldown, user_gate)
        return nil if cooldown.nil? || !cooldown.positive?
        return nil if user_gate && cooldown <= user_gate

        cooldown
      end

      # Describes where a native release-age gate can be configured: the file it
      # may appear in, the setting key, and the separator between key and value
      # ("=" for npmrc/ini-style files, ":" for YAML). Passed to
      # `max_configured_release_age` so each ecosystem parses its user-configured
      # gate through the same logic.
      class ReleaseAgeGateSetting < T::Struct
        const :filename, String
        const :key, String
        const :separator, String
      end

      class PnpmReleaseAgePolicy < T::Struct
        extend T::Sig

        const :minutes, Integer
        const :exclusions, T::Array[String]

        sig { params(name: String, version: T.nilable(Dependabot::Version)).returns(T::Boolean) }
        def excluded?(name, version: nil)
          exclusions.any? do |selector|
            package, separator, versions = selector.rpartition("@")
            package = selector if separator.empty? || package.empty?
            pattern = Regexp.new("\\A#{Regexp.escape(package).gsub('\\*', '.*')}\\z")
            next false unless pattern.match?(name)
            next true if package == selector

            version && versions.split("||").any? { |candidate| candidate.strip == version.to_s }
          end
        end
      end

      NPMRC_MIN_RELEASE_AGE_SETTING =
        ReleaseAgeGateSetting.new(filename: ".npmrc", key: "min-release-age", separator: "=")
      sig { params(files: T::Array[DependencyFile]).returns(T::Boolean) }
      def self.pnpm_project?(files)
        # Loading this eagerly creates a cycle through ShrinkwrapCompatibility.
        require "dependabot/npm_and_yarn/package_manager"

        manifest = files.find { |file| file.name == "package.json" }
        config = if manifest
                   Dependabot::Package::NpmPackageJson.from_file(manifest).package_manager_config
                 else
                   Dependabot::Package::NpmPackageManagerConfig.new
                 end
        lockfiles = {
          npm: files.find { |file| File.basename(file.name) == "npm-shrinkwrap.json" } ||
               files.find { |file| File.basename(file.name) == "package-lock.json" },
          yarn: files.find { |file| File.basename(file.name) == "yarn.lock" },
          pnpm: files.find { |file| File.basename(file.name) == "pnpm-lock.yaml" }
        }

        PackageManagerDetector.new(lockfiles, config).detect_package_manager == PNPMPackageManager::NAME
      end

      sig { params(content: String, filename: String).returns(T::Hash[String, T.untyped]) }
      def self.yaml_settings(content, filename:)
        parsed = YAML.safe_load(content, aliases: true)
        return {} if parsed.nil?
        return parsed if parsed.is_a?(Hash)

        raise Dependabot::DependencyFileNotParseable.new(filename, "Expected a YAML mapping.")
      end
      private_class_method :yaml_settings

      sig { params(files: T::Array[DependencyFile]).returns(T::Array[PnpmReleaseAgePolicy]) }
      def self.pnpm_release_age_policies(files)
        return [] unless pnpm_project?(files)

        files.filter_map do |file|
          next unless File.basename(file.name) == "pnpm-workspace.yaml"

          settings = yaml_settings(file.content.to_s, filename: file.name)
          minutes = yaml_release_age(settings, "minimumReleaseAge")
          Dependabot.logger.debug("Ignoring non-numeric release-age value in #{file.name}.") if minutes.is_a?(Float)
          next unless minutes.is_a?(Integer) && minutes.positive?

          exclusions = settings.fetch("minimumReleaseAgeExclude", [])
          unless exclusions.is_a?(Array) && exclusions.all?(String)
            raise Dependabot::MisconfiguredTooling.new("pnpm", "minimumReleaseAgeExclude must be an array of strings.")
          end

          PnpmReleaseAgePolicy.new(minutes: minutes, exclusions: exclusions)
        end
      end

      # Selection can enforce numeric gates from other files even when one gate is unreadable.
      # Native command overrides must instead use max_configured_release_age to preserve unreadable gates.
      sig do
        params(
          dependency_files: T::Array[DependencyFile],
          settings: T::Array[ReleaseAgeGateSetting]
        ).returns(T.nilable(Integer))
      end
      def self.max_numeric_configured_release_age(dependency_files, settings)
        dependency_files.filter_map do |file|
          value = max_configured_release_age([file], settings)
          next value if value.is_a?(Integer)

          Dependabot.logger.debug("Ignoring non-numeric release-age value in #{file.name}.") if value
          nil
        end.max
      end

      # A positive native gate applies globally and raises every existing cooldown field.
      sig do
        params(
          cooldown: T.nilable(Dependabot::Package::ReleaseCooldownOptions),
          days: T.nilable(Integer)
        ).returns(T.nilable(Dependabot::Package::ReleaseCooldownOptions))
      end
      def self.cooldown_with_native_release_age(cooldown, days)
        return cooldown unless days&.positive?
        return Dependabot::Package::ReleaseCooldownOptions.new(default_days: days) if cooldown.nil?

        Dependabot::Package::ReleaseCooldownOptions.new(
          default_days: [cooldown.default_days, days].max,
          semver_major_days: [cooldown.semver_major_days, days].max,
          semver_minor_days: [cooldown.semver_minor_days, days].max,
          semver_patch_days: [cooldown.semver_patch_days, days].max
        )
      end

      # The largest explicitly-configured native release-age gate across the repo's
      # dependency files, or nil when none is set. Each file whose basename matches
      # one of `settings` is parsed for a bare integer value; a present-but-non-
      # numeric value is reported as Float::INFINITY so an explicit user gate is
      # never overridden by the cooldown floor (see `higher_release_age_gate`).
      sig do
        params(
          dependency_files: T::Array[DependencyFile],
          settings: T::Array[ReleaseAgeGateSetting]
        ).returns(T.nilable(T.any(Integer, Float)))
      end
      def self.max_configured_release_age(dependency_files, settings)
        values = dependency_files.filter_map do |file|
          setting = settings.find { |candidate| candidate.filename == File.basename(file.name) }
          next unless setting

          configured_release_age(file.content.to_s, setting)
        end
        values.max
      end

      # YAML settings must be top-level keys; npmrc/INI uses the last matching line.
      # A present-but-non-numeric value is reported as Float::INFINITY.
      sig { params(content: String, setting: ReleaseAgeGateSetting).returns(T.nilable(T.any(Integer, Float))) }
      def self.configured_release_age(content, setting)
        if setting.separator == ":"
          return yaml_release_age(yaml_settings(content, filename: setting.filename), setting.key)
        end

        key = Regexp.escape(setting.key)
        separator = Regexp.escape(setting.separator)
        quoted_key = /["']?#{key}["']?/
        presence = /^\s*#{quoted_key}\s*#{separator}/
        value = /^\s*#{quoted_key}\s*#{separator}\s*["']?(\d+)["']?\s*(?:[#;].*)?$/

        last_line = content.lines.reverse_each.find { |line| line.match?(presence) }
        return unless last_line

        match = last_line.match(value)
        match ? T.must(match[1]).to_i : Float::INFINITY
      end
      private_class_method :configured_release_age

      sig do
        params(settings: T::Hash[String, T.untyped], key: String).returns(T.nilable(T.any(Integer, Float)))
      end
      def self.yaml_release_age(settings, key)
        return unless settings.key?(key)

        value = settings[key].to_s.strip
        value.match?(/\A\d+\z/) ? value.to_i : Float::INFINITY
      end
      private_class_method :yaml_release_age

      # The npm major for an unpinned project, capped to one that runs on `node_version` when it is known.
      sig { params(lockfile: T.nilable(DependencyFile), node_version: T.nilable(String)).returns(Integer) }
      def self.npm_version_numeric(lockfile, node_version: nil)
        npm_major_for_node(lockfile_npm_version(lockfile), node_version)
      end

      sig { params(lockfile: T.nilable(DependencyFile)).returns(Integer) }
      def self.lockfile_npm_version(lockfile)
        # npm 12 dropped npm-shrinkwrap.json support.
        return NPM_V11 if lockfile&.name&.end_with?(NpmPackageManager::SHRINKWRAP_LOCKFILE_NAME)

        detected_npm_version = detect_npm_version(lockfile)

        return NPM_DEFAULT_VERSION if detected_npm_version.nil? || detected_npm_version == NPM_V6

        detected_npm_version
      end
      private_class_method :lockfile_npm_version

      # Unpinned projects run the image's npm unless another version is activated.
      sig { params(node_version: T.nilable(String)).returns(T::Boolean) }
      def self.image_npm_supports_node?(node_version)
        npm_major_for_node(NPM_DEFAULT_VERSION, node_version) == NPM_DEFAULT_VERSION
      end

      # The newest npm major, not newer than `npm_version`, whose `engines.node` range includes `node_version`.
      # Older Node.js falls back to npm 8 (engines: ^12.13.0 || ^14.15.0 || >=16.0.0).
      sig { params(npm_version: Integer, node_version: T.nilable(String)).returns(Integer) }
      def self.npm_major_for_node(npm_version, node_version)
        return npm_version if npm_version < NPM_V9
        return npm_version unless node_version && Dependabot::Version.correct?(node_version)

        node = Dependabot::Version.new(node_version)
        supported = NPM_NODE_SUPPORT.select { |major, _| major <= npm_version }.find do |_, ranges|
          ranges.any? do |min, max|
            node >= Dependabot::Version.new(min) && (max.nil? || node < Dependabot::Version.new(max))
          end
        end

        supported ? supported.first : NPM_V8
      end

      sig { params(lockfile: T.nilable(DependencyFile)).returns(T.nilable(Integer)) }
      def self.detect_npm_version(lockfile)
        lockfile_content = lockfile&.content
        return NPM_DEFAULT_VERSION if lockfile_content.nil? || lockfile_content.strip.empty?

        version_from_lockfile_content(lockfile_content)
      rescue JSON::ParserError
        NPM_DEFAULT_VERSION # Fallback to default if the lockfile content cannot be parsed
      end
      private_class_method :detect_npm_version

      sig { params(lockfile_content: String).returns(T.nilable(Integer)) }
      def self.version_from_lockfile_content(lockfile_content)
        parsed_lockfile = JSON.parse(lockfile_content)
        lockfile_version_str = parsed_lockfile["lockfileVersion"]

        return NPM_DEFAULT_VERSION if lockfile_version_str.nil? || lockfile_version_str.to_s.strip.empty?

        lockfile_version = lockfile_version_str.to_i
        return NPM_V12 if lockfile_version >= 3
        return NPM_V8 if lockfile_version >= 2

        NPM_V6 if lockfile_version >= 1
      end
      private_class_method :version_from_lockfile_content

      sig { params(yarn_lock: T.nilable(DependencyFile)).returns(Integer) }
      def self.yarn_version_numeric(yarn_lock)
        lockfile_content = yarn_lock&.content

        return YARN_DEFAULT_VERSION if lockfile_content.nil? || lockfile_content.strip.empty?

        if yarn_berry?(yarn_lock)
          YARN_DEFAULT_VERSION
        else
          YARN_FALLBACK_VERSION
        end
      end

      # Mapping from lockfile versions to PNPM versions is at
      # https://github.com/pnpm/spec/tree/274ff02de23376ad59773a9f25ecfedd03a41f64/lockfile, but simplify it for now.

      sig { params(pnpm_lock: T.nilable(DependencyFile)).returns(Integer) }
      def self.pnpm_version_numeric(pnpm_lock)
        lockfile_content = pnpm_lock&.content

        return PNPM_DEFAULT_VERSION if !lockfile_content || lockfile_content.strip.empty?

        pnpm_lockfile_version_str = pnpm_lockfile_version(pnpm_lock)

        return PNPM_FALLBACK_VERSION unless pnpm_lockfile_version_str

        pnpm_lockfile_version = pnpm_lockfile_version_str.to_f

        return PNPM_V10 if pnpm_lockfile_version >= 9.0
        return PNPM_V8 if pnpm_lockfile_version >= 6.0
        return PNPM_V7 if pnpm_lockfile_version >= 5.4

        PNPM_FALLBACK_VERSION
      end

      # pnpm 11.23+ refuses `update <name>@<version>` when <name> is not a direct
      # dependency of any selected project. Older pnpm ignored the version for such
      # packages and updated them to whatever a fresh install resolves.
      PNPM_INDIRECT_DEP_VERSION_ERROR = /ERR_PNPM_UPDATE_VERSION_ON_INDIRECT_DEP/
      PNPM_INDIRECT_DEP_NAME = /"(?<name>[^"]+)" \(requested "[^"]+"\)/

      # Names of the packages pnpm refused to pin because they are not direct
      # dependencies, or an empty array when the error is something else.
      sig { params(error_message: String).returns(T::Array[String]) }
      def self.pnpm_indirect_dependency_names(error_message)
        # pnpm 12 hard-wraps long lines, which can split `"<name>" (requested "<version>")` across lines
        message = PnpmErrorMessage.normalize(error_message)
        return [] unless message.match?(PNPM_INDIRECT_DEP_VERSION_ERROR)

        message.scan(PNPM_INDIRECT_DEP_NAME).flatten
      end

      # A one-off failure of `pnpm -v` (for example while Corepack fetches the binary) should not leave the version
      # unknown, so the probe is tried this many times.
      PNPM_VERSION_PROBE_ATTEMPTS = 2

      # The concrete pnpm version that will run for this update. Returns nil when
      # the version can't be determined. Used to gate version-specific config such as
      # `minimumReleaseAge` (added in pnpm 10.16) and `minimumReleaseAgeStrict`
      # (added in pnpm 11.0), which older pnpm versions silently ignore.
      sig { returns(T.nilable(Dependabot::Version)) }
      def self.pnpm_version
        pnpm_version!
      rescue StandardError => e
        Dependabot.logger.warn("Could not determine pnpm version to gate release-age settings: #{e.message}")
        nil
      end

      # Like pnpm_version, but raises the error of the last attempt, so a caller that cannot go on without the
      # version can report why it is unknown.
      sig { returns(Dependabot::Version) }
      def self.pnpm_version!
        last_error = T.let(nil, T.nilable(StandardError))

        PNPM_VERSION_PROBE_ATTEMPTS.times do |attempt|
          version = version_from_output(run_selected_pnpm("-v", fingerprint: "-v"))
          raise ArgumentError, "pnpm printed an empty version" if version.empty?

          return Version.new(version)
        rescue StandardError => e
          last_error = e
          Dependabot.logger.warn(
            "Could not determine pnpm version (attempt #{attempt + 1} of #{PNPM_VERSION_PROBE_ATTEMPTS}): " \
            "#{e.message}"
          )
        end

        raise T.must(last_error)
      end

      # The concrete npm version that will run. Returns nil when it can't be determined.
      # Used to gate `--min-release-age`, added in npm 11.10.
      #
      # Mirrors run_npm_command's own branching: without a selector, update commands
      # run the local `npm` binary directly (bypassing Corepack), which can differ
      # from Corepack's unqualified default. Only route through Corepack once a
      # selector is active, so this reflects the npm version that will actually run.
      sig { returns(T.nilable(Dependabot::Version)) }
      def self.npm_version
        raw = if npm_version_selector
                package_manager_version(npm_package_manager_name, env: merge_corepack_env(nil))
              else
                local_package_manager_version(NpmPackageManager::NAME)
              end
        Version.new(raw)
      rescue StandardError => e
        Dependabot.logger.warn("Could not determine npm version to gate release-age settings: #{e.message}")
        nil
      end

      sig do
        params(
          env: T.nilable(T::Hash[String, String]),
          package_manager: T.nilable(String)
        ).returns(T.nilable(T::Hash[String, String]))
      end
      def self.node_env(env = nil, package_manager: nil)
        directory = node_version_manager&.bin_directory
        return env unless directory

        if (minimum_version = minimum_node_version_for(package_manager))
          project_node_version = Version.new(
            Dependabot::SharedHelpers.run_shell_command(
              "#{File.join(directory, 'node')} -v", fingerprint: "node -v"
            ).strip.delete_prefix("v")
          )
          return env if project_node_version < minimum_version
        end

        inherited_path = (env || {}).fetch("PATH", ENV.fetch("PATH"))
        path = [NodeVersionManager::TOOLS_DIRECTORY, directory, inherited_path].join(":")
        (env || {}).merge("PATH" => path, "DEPENDABOT_PROJECT_NODE" => File.join(directory, "node"))
      end

      sig { params(package_manager: T.nilable(String)).returns(T.nilable(Version)) }
      def self.minimum_node_version_for(package_manager)
        return unless package_manager

        name, version = package_manager.split("@", 2)
        return unless name == YarnPackageManager::NAME

        version ||= package_manager_pin(dependency_files || [])&.delete_prefix("#{YarnPackageManager::NAME}@")
        return unless version && Version.new(version).major >= 4

        YARN_4_MINIMUM_NODE_VERSION
      end
      private_class_method :minimum_node_version_for

      sig { returns(T.nilable(NodeVersionManager)) }
      def self.node_version_manager
        return unless ENV.key?("NVM_DIR")

        files = dependency_files
        return unless files

        manifest = files.find { |file| file.name == "package.json" && !file.support_file }
        return unless manifest

        requirements, preferred = NodeVersionManager.requirements_from_file(
          manifest, version_file: node_version_file(files)
        )
        return if requirements.empty? && !preferred

        manager = T.cast(Thread.current[:npm_and_yarn_node_version_manager], T.nilable(NodeVersionManager))
        return manager if [manager&.requirements, manager&.preferred_requirement] == [requirements, preferred]

        manager = NodeVersionManager.new(requirements, preferred_requirement: preferred)
        Thread.current[:npm_and_yarn_node_version_manager] = manager
        manager
      end
      private_class_method :node_version_manager

      sig { params(files: T::Array[DependencyFile]).returns(T.nilable(DependencyFile)) }
      def self.node_version_file(files)
        %w(.nvmrc .node-version).each do |name|
          file = files.find { |candidate| candidate.name == name }
          return file if file
        end
        nil
      end
      private_class_method :node_version_file

      # True when the running npm supports `--min-release-age` (npm 11.10+).
      sig { returns(T::Boolean) }
      def self.npm_supports_min_release_age?
        version = npm_version
        return false if version.nil?

        supported = version >= Version.new(NPM_MINIMUM_RELEASE_AGE_VERSION)
        if supported
          Dependabot.logger.info("npm #{version} supports --min-release-age.")
        else
          Dependabot.logger.info(
            "npm #{version} does not support --min-release-age (requires 11.10.0+); the release-age " \
            "cooldown gate will not be applied to transitive dependencies."
          )
        end
        supported
      end

      # Resolves an explicit string setting from the repo's `.npmrc` files,
      # reading the last matching line (highest precedence). Returns nil if unset.
      sig { params(key: String, dependency_files: T.nilable(T::Array[DependencyFile])).returns(T.nilable(String)) }
      def self.npmrc_configured_setting(key, dependency_files = self.dependency_files)
        return nil unless dependency_files

        npmrc_files = dependency_files.select { |f| File.basename(f.name) == ".npmrc" }
        return nil if npmrc_files.empty?

        escaped_key = Regexp.escape(key)
        presence = /^\s*["']?#{escaped_key}["']?\s*=/
        value_pattern = /^\s*["']?#{escaped_key}["']?\s*=\s*["']?([^#;\s"']+)["']?\s*(?:[#;].*)?$/

        values = npmrc_files.filter_map do |file|
          last_line = file.content.to_s.lines.reverse_each.find { |line| line.match?(presence) }
          next unless last_line

          match = last_line.match(value_pattern)
          match ? match[1] : ""
        end

        values.last
      end

      # Returns the CLI flags (`--allow-git=all`, `--allow-remote=all`) to append for npm 12+,
      # respecting explicit `.npmrc` settings (omits `--allow-git` if `allow-git` is set,
      # and `--allow-remote` if `allow-remote` is set).
      # If running npm < 12, returns an empty array.
      sig do
        params(
          dependency_files: T.nilable(T::Array[DependencyFile]),
          npm_ver: T.nilable(Dependabot::Version)
        ).returns(T::Array[String])
      end
      def self.npm_allow_flags(dependency_files = self.dependency_files, npm_ver: nil)
        version = npm_ver || npm_version
        return [] if version.nil? || version < Version.new(NPM_ALLOW_FLAGS_MIN_VERSION)

        flags = []
        flags << "--allow-git=all" unless npmrc_configured_setting("allow-git", dependency_files)
        flags << "--allow-remote=all" unless npmrc_configured_setting("allow-remote", dependency_files)
        flags
      end

      sig do
        params(
          key: String,
          default_value: String,
          dependency_files: T.nilable(T::Array[DependencyFile])
        ).returns(T.untyped)
      end
      def self.fetch_yarnrc_yml_value(key, default_value, dependency_files: nil)
        yarnrc_file = dependency_files&.find { |file| file.name.end_with?(".yarnrc.yml") }
        yarnrc_content = if dependency_files
                           yarnrc_file&.content
                         elsif File.exist?(".yarnrc.yml")
                           File.read(".yarnrc.yml")
                         end
        return default_value unless yarnrc_content

        yarnrc = YAML.safe_load(yarnrc_content)
        yarnrc ? yarnrc.fetch(key, default_value) : default_value
      end

      sig { params(package_lock: T.nilable(DependencyFile)).returns(T::Boolean) }
      def self.parse_npm8?(package_lock)
        return true unless package_lock&.content

        detected_npm = detect_npm_version(package_lock)
        # For conversion reading properly from npm 6 lockfile we need to check if detected version is npm 6
        detected_npm.nil? || detected_npm != NPM_V6
      end

      sig { params(yarn_lock: T.nilable(DependencyFile)).returns(T::Boolean) }
      def self.yarn_berry?(yarn_lock)
        return false if yarn_lock.nil? || yarn_lock.content.nil?

        yaml = YAML.safe_load(T.must(yarn_lock.content))
        yaml.key?("__metadata")
      rescue StandardError
        false
      end

      sig { returns(T.any(Integer, T.noreturn)) }
      def self.yarn_major_version
        retries = 0
        yarn_version.major
      rescue Dependabot::SharedHelpers::HelperSubprocessFailed => e
        # Should never happen, can probably be removed once this settles
        raise "Failed to replace ENV, not sure why" if T.must(retries).positive?

        message = e.message

        missing_env_var_regex = %r{Environment variable not found \((?:[^)]+)\) in #{Dir.pwd}/(?<path>\S+)}

        if message.match?(missing_env_var_regex)
          match = T.must(message.match(missing_env_var_regex))
          path = T.must(match.named_captures["path"])

          File.write(path, File.read(path).gsub(/\$\{[^}-]+\}/, ""))
          retries = T.must(retries) + 1

          retry
        end

        handle_subprocess_failure(e)
      end

      sig { params(error: StandardError).returns(T.noreturn) }
      def self.handle_subprocess_failure(error)
        message = error.message
        if YARN_PATH_NOT_FOUND.match?(message)
          error = T.must(T.must(YARN_PATH_NOT_FOUND.match(message))[:error]).sub(Dir.pwd, ".")
          raise MisconfiguredTooling.new("Yarn", error)
        end

        if message.include?("Internal Error") && message.include?(".yarnrc.yml")
          raise MisconfiguredTooling.new("Invalid .yarnrc.yml file", message)
        end

        raise
      end

      sig { returns(T::Boolean) }
      def self.yarn_zero_install?
        File.exist?(".pnp.cjs")
      end

      sig { returns(T::Boolean) }
      def self.yarn_offline_cache?
        yarn_cache_dir = fetch_yarnrc_yml_value("cacheFolder", ".yarn/cache")
        File.exist?(yarn_cache_dir) && (fetch_yarnrc_yml_value("nodeLinker", "") == "node-modules")
      end

      sig { returns(String) }
      def self.yarn_berry_args
        if yarn_major_version == 2
          ""
        elsif yarn_berry_skip_build?
          "--mode=skip-build"
        else
          # We only want this mode if the cache is not being updated/managed
          # as this improperly leaves old versions in the cache
          "--mode=update-lockfile"
        end
      end

      sig { returns(T::Boolean) }
      def self.yarn_berry_skip_build?
        yarn_major_version >= YARN_V3 && (yarn_zero_install? || yarn_offline_cache?)
      end

      sig { returns(T::Boolean) }
      def self.yarn_berry_disable_scripts?
        yarn_major_version == YARN_V2 || !yarn_zero_install?
      end

      sig { returns(T::Boolean) }
      def self.yarn_4_or_higher?
        yarn_major_version >= 4
      end

      sig { returns(Version) }
      def self.yarn_version
        output = run_single_yarn_command("--version", stderr_to_stdout: false)
        # Require a standalone version line: Version.new would otherwise extract a version embedded in other text,
        # such as the URL in a Corepack download notice.
        version = output.lines.map(&:strip).reverse.find { |line| line.match?(/\A\d+\.\d+\.\d+\S*\z/) }
        raise ArgumentError, "Yarn version output did not contain a version: #{output.strip.inspect}" unless version

        Version.new(version)
      end
      private_class_method :yarn_version

      sig { returns(T::Boolean) }
      def self.yarn_berry_supports_minimal_age_gate?
        version = yarn_version
        supported = version >= Version.new("4.10.0")
        if supported
          Dependabot.logger.info("Yarn #{version} supports npmMinimalAgeGate.")
        else
          Dependabot.logger.info(
            "Yarn #{version} does not support npmMinimalAgeGate (requires 4.10.0+). " \
            "YARN_NPM_MINIMAL_AGE_GATE will not be set."
          )
        end
        supported
      rescue StandardError => e
        Dependabot.logger.warn(
          "Could not determine Yarn version to check npmMinimalAgeGate support: #{e.message}. " \
          "Assuming unsupported (returning false). YARN_NPM_MINIMAL_AGE_GATE will not be set, so the " \
          "security-update `=0` bypass cannot be applied — any release-age gate configured in " \
          ".yarnrc.yml (npmMinimalAgeGate) or enforced by the registry may still block security updates."
        )
        false
      end

      sig { returns(T.nilable(String)) }
      def self.setup_yarn_berry
        # Always disable immutable installs so yarn's CI detection doesn't prevent updates.
        run_single_yarn_command("config set enableImmutableInstalls false")
        # Do not generate a cache if offline cache disabled. Otherwise side effects may confuse further checks
        run_single_yarn_command("config set enableGlobalCache true") unless yarn_berry_skip_build?
        # We never want to execute postinstall scripts, either set this config or mode=skip-build must be set
        run_single_yarn_command("config set enableScripts false") if yarn_berry_disable_scripts?
        if (http_proxy = ENV.fetch("HTTP_PROXY", false))
          run_single_yarn_command("config set httpProxy #{http_proxy}", fingerprint: "config set httpProxy <proxy>")
        end
        if (https_proxy = ENV.fetch("HTTPS_PROXY", false))
          run_single_yarn_command("config set httpsProxy #{https_proxy}", fingerprint: "config set httpsProxy <proxy>")
        end
        return unless (ca_file_path = ENV.fetch("NODE_EXTRA_CA_CERTS", false))

        if yarn_4_or_higher?
          run_single_yarn_command("config set httpsCaFilePath #{ca_file_path}")
        else
          run_single_yarn_command("config set caFilePath #{ca_file_path}")
        end
      end

      # Run any number of yarn commands while ensuring that `enableScripts` is
      # set to false. Yarn commands should _not_ be ran outside of this helper
      # to ensure that postinstall scripts are never executed, as they could
      # contain malicious code.
      sig { params(commands: T::Array[String], env: T.nilable(T::Hash[String, String])).void }
      def self.run_yarn_commands(*commands, env: nil)
        setup_yarn_berry
        commands.each do |cmd, fingerprint|
          run_single_yarn_command(cmd, fingerprint: fingerprint, env: env) if cmd
        end
      end

      # Run single npm command returning stdout/stderr.
      sig do
        params(
          command: String,
          fingerprint: T.nilable(String),
          env: T.nilable(T::Hash[String, String])
        ).returns(String)
      end
      def self.run_npm_command(command, fingerprint: command, env: nil)
        unless npm_version_selector
          return with_subprocess_error_context(NpmPackageManager::NAME, command, env) do
            Dependabot::SharedHelpers.run_shell_command(
              "#{NpmPackageManager::NAME} #{command}",
              fingerprint: "#{NpmPackageManager::NAME} #{fingerprint || command}",
              output_observer: ->(output) { command_observer(output) },
              env: node_env(env)
            )
          end
        end

        package_manager_run_command(
          npm_package_manager_name,
          command,
          fingerprint: fingerprint,
          output_observer: ->(output) { command_observer(output) },
          env: merge_corepack_env(env)
        )
      end

      sig { returns(String) }
      def self.npm_package_manager_name
        selector = npm_version_selector
        selector ? "#{NpmPackageManager::NAME}@#{selector}" : NpmPackageManager::NAME
      end
      private_class_method :npm_package_manager_name

      sig do
        params(output: String)
          .returns(T::Hash[Symbol, T.untyped])
      end
      def self.command_observer(output)
        # Observe the output for specific error
        return {} unless output.include?("npm ERR! ERESOLVE")

        {
          gracefully_stop: true, # value must be a String
          reason: "NPM Resolution Error"
        }
      end

      sig { returns(T.nilable(String)) }
      def self.node_version
        # Runtime selection failures must not be swallowed by optional version detection.
        node_env
        detect_node_version
      end

      sig { returns(T.nilable(String)) }
      def self.detect_node_version
        version = run_node_command("-v", fingerprint: "-v").strip

        # Validate the output format (e.g., "v20.18.1" or "20.18.1")
        if version.match?(/^v?\d+(\.\d+){2}$/)
          parsed_version = version.strip.delete_prefix("v") # Remove the "v" prefix if present
          Dependabot.logger.info("Using node version: #{parsed_version}")
          parsed_version
        end
      rescue StandardError => e
        Dependabot.logger.error("Error retrieving Node.js version: #{e.message}")
        nil
      end
      private_class_method :detect_node_version

      sig { params(command: String, fingerprint: T.nilable(String)).returns(String) }
      def self.run_node_command(command, fingerprint: nil)
        env = node_env
        directory = node_version_manager&.bin_directory
        # Ruby resolves a bare executable against the parent's PATH, not the subprocess environment.
        executable = directory ? File.join(directory, "node") : "node"
        full_command = "#{executable} #{command}"

        Dependabot.logger.info("Running node command: #{full_command}")

        result = Dependabot::SharedHelpers.run_shell_command(
          full_command,
          fingerprint: "node #{fingerprint || command}",
          **(env ? { env: env } : {})
        )

        Dependabot.logger.info("Command executed successfully: #{full_command}")
        result
      rescue StandardError => e
        Dependabot.logger.error("Error running node command: #{full_command}, Error: #{e.message}")
        raise
      end

      # Setup yarn and run a single yarn command returning stdout/stderr
      sig do
        params(
          command: String,
          fingerprint: T.nilable(String),
          env: T.nilable(T::Hash[String, String])
        ).returns(String)
      end
      def self.run_yarn_command(command, fingerprint: nil, env: nil)
        setup_yarn_berry
        run_single_yarn_command(command, fingerprint: fingerprint, env: env)
      end

      # Run single pnpm command returning stdout/stderr
      sig do
        params(
          command: String,
          fingerprint: T.nilable(String),
          env: T.nilable(T::Hash[String, String])
        ).returns(String)
      end
      def self.run_pnpm_command(command, fingerprint: nil, env: nil)
        run_selected_pnpm(command, fingerprint: fingerprint, env: env)
      end

      # Runs pnpm as the version the repository needs: the default, or the major that wrote an older lockfile.
      sig do
        params(
          command: String,
          fingerprint: T.nilable(String),
          env: T.nilable(T::Hash[String, String])
        ).returns(String)
      end
      def self.run_selected_pnpm(command, fingerprint: nil, env: nil)
        selected_version = selected_pnpm_version_for_files(dependency_files)

        if selected_version
          return package_manager_run_command(
            "#{PNPMPackageManager::NAME}@#{selected_version}",
            command,
            fingerprint: fingerprint,
            env: merge_corepack_env(env)
          )
        end

        with_subprocess_error_context(PNPMPackageManager::NAME, command, env) do
          Dependabot::SharedHelpers.run_shell_command(
            "pnpm #{command}",
            fingerprint: "pnpm #{fingerprint || command}",
            env: node_env(merge_pnpm_integrity_keys(env))
          )
        end
      end

      # pnpm's launcher downloads its native binary from the registry in pnpm's config and verifies it against
      # COREPACK_INTEGRITY_KEYS, so it needs the keys a replaces-base registry re-signs packages with. Only the keys
      # are passed: they include npm's own, and the registry stays with pnpm's config and Corepack's default.
      sig { params(env: T.nilable(T::Hash[String, String])).returns(T.nilable(T::Hash[String, String])) }
      def self.merge_pnpm_integrity_keys(env)
        return env if env&.key?(RegistryHelper::COREPACK_INTEGRITY_KEYS_ENV)
        return env if ENV.key?(RegistryHelper::COREPACK_INTEGRITY_KEYS_ENV)

        keys = build_corepack_env_variables&.fetch(RegistryHelper::COREPACK_INTEGRITY_KEYS_ENV, nil)
        return env unless keys

        { RegistryHelper::COREPACK_INTEGRITY_KEYS_ENV => keys }.merge(env || {})
      end
      private_class_method :merge_pnpm_integrity_keys

      # The pnpm major to run for a repository whose lockfile is older than the default pnpm reads (5.4 is pnpm 7,
      # 6.x is pnpm 8). Nil when the default should run: the lockfile is readable, unknown, or too old for any
      # supported pnpm, or pnpm is pinned, in which case Corepack already runs the pinned version.
      sig do
        params(
          lockfile_version: T.nilable(String),
          package_manager_pin: T.nilable(String)
        ).returns(T.nilable(String))
      end
      def self.matching_pnpm_major(lockfile_version:, package_manager_pin:)
        return if lockfile_version.nil?
        return if package_manager_pin&.start_with?("#{PNPMPackageManager::NAME}@")

        version = lockfile_version.to_f
        return if version >= PNPM_MIN_DEFAULT_LOCKFILE_VERSION
        return PNPM_V8.to_s if version >= 6.0

        PNPM_V7.to_s if version >= 5.4
      end

      # The pnpm major for the repository's lockfile (see matching_pnpm_major). Only a lockfile in the job's own
      # directory is used. A lockfile in an ancestor directory (a workspace root above the job) is not: Corepack
      # honors a `packageManager` pin in that ancestor's package.json, which the file fetcher does not fetch, so
      # choosing a pnpm here could override a pin that is not visible.
      sig { params(files: T.nilable(T::Array[Dependabot::DependencyFile])).returns(T.nilable(String)) }
      def self.matching_pnpm_major_for_files(files)
        return unless files

        lockfile = files.find { |file| file.name == PNPMPackageManager::LOCKFILE_NAME }
        return unless lockfile&.content

        matching_pnpm_major(
          lockfile_version: pnpm_lockfile_version(lockfile),
          package_manager_pin: package_manager_pin(files)
        )
      end

      # The pnpm to run for a repository: the major its lockfile needs, or a version its `engines.pnpm` accepts.
      sig { params(files: T.nilable(T::Array[Dependabot::DependencyFile])).returns(T.nilable(String)) }
      def self.selected_pnpm_version_for_files(files)
        return unless files

        matching_pnpm_major_for_files(files) || engines_pnpm_version_for_files(files)
      end

      # See selected_pnpm_version_for_files, for callers that already hold the lockfile and the requirements.
      sig do
        params(
          lockfile: T.nilable(Dependabot::DependencyFile),
          engines_requirement: T.nilable(String),
          package_manager_pin: T.nilable(String)
        ).returns(T.nilable(String))
      end
      def self.selected_pnpm_version(lockfile:, engines_requirement:, package_manager_pin:)
        matching_pnpm_major(
          lockfile_version: lockfile&.content && pnpm_lockfile_version(lockfile),
          package_manager_pin: package_manager_pin
        ) || engines_pnpm_version(requirement: engines_requirement, package_manager_pin: package_manager_pin)
      end

      # See engines_pnpm_version. Only the job's own package.json is read, as for a `packageManager` pin.
      sig { params(files: T.nilable(T::Array[Dependabot::DependencyFile])).returns(T.nilable(String)) }
      def self.engines_pnpm_version_for_files(files)
        return unless files

        engines_pnpm_version(
          requirement: pnpm_engines_requirement(files),
          package_manager_pin: package_manager_pin(files)
        )
      end

      # The pnpm to run for a repository whose `engines.pnpm` the pnpm in the image does not satisfy: pnpm enforces
      # the requirement on the project itself, so the default pnpm refuses to install. Nil when the default pnpm is
      # accepted, pnpm is pinned, in which case Corepack already runs the pinned version, or no supported pnpm
      # satisfies the requirement, which pnpm then reports as an unsupported engine.
      sig do
        params(
          requirement: T.nilable(String),
          package_manager_pin: T.nilable(String)
        ).returns(T.nilable(String))
      end
      def self.engines_pnpm_version(requirement:, package_manager_pin:)
        return if requirement.nil?
        return if package_manager_pin&.start_with?("#{PNPMPackageManager::NAME}@")

        supported = PNPMPackageManager::SUPPORTED_VERSIONS
        # A major is only accepted when every release in it satisfies the requirement, since Corepack resolves
        # `pnpm@<major>` to whichever release of that major it finds (see ConstraintHelper).
        accepted_majors = ConstraintHelper.matching_versions_for(requirement, supported, supported)
        # The image provides the latest supported pnpm, so a requirement that major satisfies needs no selection
        return if accepted_majors.include?(supported.max)

        highest_major = accepted_majors.max
        return highest_major.to_s if highest_major

        exact_pnpm_version_for(requirement)
      rescue Gem::Requirement::BadRequirementError
        nil
      end

      # An exact requirement (e.g. "12.3.4") is satisfied by no whole major, so the version itself is run, as long
      # as Dependabot supports its major.
      sig { params(requirement: String).returns(T.nilable(String)) }
      def self.exact_pnpm_version_for(requirement)
        version = ConstraintHelper.find_highest_version_from_constraint_expression(
          requirement, PNPMPackageManager::SUPPORTED_VERSIONS
        )
        version if version && supported_pnpm_major?(version)
      end
      private_class_method :exact_pnpm_version_for

      sig { params(version: String).returns(T::Boolean) }
      def self.supported_pnpm_major?(version)
        major = Version.new(version).segments.first
        PNPMPackageManager::SUPPORTED_VERSIONS.any? { |supported| supported.segments.first == major }
      rescue ArgumentError
        false
      end
      private_class_method :supported_pnpm_major?

      # The `engines.pnpm` of the job's own package.json.
      sig { params(files: T::Array[Dependabot::DependencyFile]).returns(T.nilable(String)) }
      def self.pnpm_engines_requirement(files)
        manifest = files.find { |file| file.name == "package.json" }
        return unless manifest&.content

        engines = JSON.parse(T.must(manifest.content))["engines"]
        return unless engines.is_a?(Hash)

        requirement = engines[PNPMPackageManager::NAME]
        requirement if requirement.is_a?(String) && !requirement.strip.empty?
      rescue JSON::ParserError
        nil
      end
      private_class_method :pnpm_engines_requirement

      # The `packageManager` of the job's own package.json.
      sig { params(files: T::Array[Dependabot::DependencyFile]).returns(T.nilable(String)) }
      def self.package_manager_pin(files)
        manifest = files.find { |file| file.name == "package.json" }
        return unless manifest&.content

        pin = JSON.parse(T.must(manifest.content))["packageManager"]
        pin.is_a?(String) ? pin : nil
      rescue JSON::ParserError
        nil
      end

      # Run a single Yarn command, merging stderr into stdout by default.
      sig do
        params(
          command: String,
          fingerprint: T.nilable(String),
          env: T.nilable(T::Hash[String, String]),
          stderr_to_stdout: T::Boolean
        ).returns(String)
      end
      def self.run_single_yarn_command(command, fingerprint: nil, env: nil, stderr_to_stdout: true)
        with_subprocess_error_context(YarnPackageManager::NAME, command, env) do
          Dependabot::SharedHelpers.run_shell_command(
            "yarn #{command}",
            fingerprint: "yarn #{fingerprint || command}",
            env: node_env(env, package_manager: YarnPackageManager::NAME),
            stderr_to_stdout: stderr_to_stdout
          )
        end
      end

      # Activate the package manager for specified version by using corepack
      sig do
        params(
          name: String,
          version: String,
          env: T.nilable(T::Hash[String, String])
        )
          .returns(String)
      end
      def self.install(name, version, env: {})
        Dependabot.logger.info("Installing \"#{name}@#{version}\"")

        begin
          # Try to activate the specified version
          output = package_manager_activate(name, version, env: env)

          # Confirm success based on the output
          if output.include?("immediate activation...")
            Dependabot.logger.info("#{name}@#{version} successfully installed.")

            Dependabot.logger.info("Activating currently installed version of #{name}: #{version}")
          else
            Dependabot.logger.error("Corepack installation output unexpected: #{output}")
            fallback_to_local_version(name, env: env)
          end
        rescue StandardError => e
          Dependabot.logger.error("Error activating #{name}@#{version}: #{e.message}")
          fallback_to_local_version(name, env: env)
        end

        # Verify the installed version
        installed_version = package_manager_version(name, env: env)

        installed_version
      end

      # Attempt to activate the local version of the package manager
      sig { params(name: String, env: T.nilable(T::Hash[String, String])).returns(String) }
      def self.fallback_to_local_version(name, env: {})
        return "Corepack does not support #{name}" unless corepack_supported_package_manager?(name)

        Dependabot.logger.info("Falling back to activate the currently installed version of #{name}.")

        # Fetch the currently installed version directly from the environment
        current_version = local_package_manager_version(name)
        Dependabot.logger.info("Activating currently installed version of #{name}: #{current_version}")

        # Prepare the existing version
        package_manager_activate(name, current_version, env: env)
      end

      # Install the package manager for specified version by using corepack
      sig do
        params(
          name: String,
          version: String,
          env: T.nilable(T::Hash[String, String])
        )
          .returns(String)
      end
      def self.package_manager_install(name, version, env: {})
        return "Corepack does not support #{name}" unless corepack_supported_package_manager?(name)

        run_corepack_command(
          "corepack install #{name}@#{version} --global --cache-only",
          fingerprint: "corepack install <name>@<version> --global --cache-only",
          env: env,
          package_manager: "#{name}@#{version}"
        )
      end

      # Prepare the package manager for use by using corepack
      sig { params(name: String, version: String, env: T.nilable(T::Hash[String, String])).returns(String) }
      def self.package_manager_activate(name, version, env: {})
        return "Corepack does not support #{name}" unless corepack_supported_package_manager?(name)

        run_corepack_command(
          "corepack prepare #{name}@#{version} --activate",
          fingerprint: "corepack prepare <name>@<version> --activate",
          env: env,
          package_manager: "#{name}@#{version}"
        )
      end

      # Fetch the currently installed version of the package manager directly
      # from the system without involving Corepack
      sig { params(name: String).returns(String) }
      def self.local_package_manager_version(name)
        env = node_env(package_manager: name)
        output = Dependabot::SharedHelpers.run_shell_command(
          "#{name} -v",
          fingerprint: "#{name} -v",
          stderr_to_stdout: false,
          **(env ? { env: env } : {})
        )
        version = version_from_output(output)
        register_package_manager_version(name, version)
        version
      end

      # Corepack can't provide the requested npm, so the image's npm would be used. Fail instead of silently
      # updating with a different npm major than the one requested.
      sig { params(version: String).void }
      def self.raise_unless_local_npm_major_matches!(version)
        local_major = Version.new(local_package_manager_version(NpmPackageManager::NAME)).segments.first
        return if local_major.to_s == version[/\A\d+/]

        raise ToolVersionNotSupported.new(
          NpmPackageManager::NAME.upcase,
          version,
          NpmPackageManager::SUPPORTED_VERSIONS.map { |v| "#{v}.*" }.join(", ")
        )
      end

      # The version a `-v` command printed. The launcher can print a download message (pnpm 12 fetching its native
      # binary) or a warning before it, so take the last version-like line.
      sig { params(output: String).returns(String) }
      def self.version_from_output(output)
        lines = output.lines.map(&:strip)
        lines.reverse.find { |line| line.match?(/\A\d+\.\d+\.\d+\S*\z/) } || output.strip
      end

      # Get the version of the package manager by using corepack
      sig { params(name: String, env: T.nilable(T::Hash[String, String])).returns(String) }
      def self.package_manager_version(name, env: nil)
        Dependabot.logger.info("Fetching version for package manager: #{name}")

        version = version_from_output(package_manager_run_command(name, "-v", env: env))

        Dependabot.logger.info("Installed version of #{name}: #{version}")

        version
      rescue StandardError => e
        Dependabot.logger.error("Error fetching version for package manager #{name}: #{e.message}")
        raise
      end

      # Run single command on package manager returning stdout/stderr
      sig do
        params(
          name: String,
          command: String,
          fingerprint: T.nilable(String),
          output_observer: CommandHelpers::OutputObserver,
          env: T.nilable(T::Hash[String, String])
        ).returns(String)
      end
      def self.package_manager_run_command(
        name,
        command,
        fingerprint: nil,
        output_observer: nil,
        env: nil
      )
        with_subprocess_error_context(name, command, env) do
          run_corepack_command(
            "corepack #{name} #{command}",
            fingerprint: "corepack #{name} #{fingerprint || command}",
            output_observer: output_observer,
            env: env,
            package_manager: name
          )
        end
      end

      # Run a corepack shell command, retrying once with signature verification
      # disabled when a configured private registry strips `dist.signatures`
      # from its version endpoint (a known Artifactory behaviour that otherwise
      # aborts the run with COREPACK_SIGNATURE_METADATA_ERROR).
      # Corepack >=0.36 first checks package-root metadata; this retry still
      # applies when that endpoint also omits signatures.
      sig do
        params(
          full_command: String,
          fingerprint: String,
          output_observer: CommandHelpers::OutputObserver,
          env: T.nilable(T::Hash[String, String]),
          package_manager: T.nilable(String)
        ).returns(String)
      end
      def self.run_corepack_command(
        full_command,
        fingerprint:,
        output_observer: nil,
        env: nil,
        package_manager: nil
      )
        run_corepack_shell_command(
          full_command,
          fingerprint: fingerprint,
          output_observer: output_observer,
          env: env,
          package_manager: package_manager
        )
      rescue StandardError => e
        Dependabot.logger.error("Error running package manager command: #{full_command}, Error: #{e.message}")

        raise_registry_error_if_not_found(e)

        if retry_without_signature_verification?(error: e, env: env)
          retry_env = T.must(env).merge(RegistryHelper::COREPACK_INTEGRITY_KEYS_ENV => "")
          Dependabot.logger.warn(
            "Corepack signature verification failed against the configured private registry. " \
            "Retrying once with COREPACK_INTEGRITY_KEYS disabled for this command only."
          )

          return run_corepack_shell_command(
            full_command,
            fingerprint: fingerprint,
            output_observer: output_observer,
            env: retry_env,
            package_manager: package_manager
          )
        end

        raise
      end

      sig { params(env: T.nilable(T::Hash[String, String])).returns(T.nilable(T::Hash[String, String])) }
      def self.merge_corepack_env(env)
        corepack_env = build_corepack_env_variables
        return env if corepack_env.nil? || corepack_env.empty?
        return corepack_env if env.nil?

        corepack_env.merge(env)
      end

      sig { returns(T.nilable(T::Hash[String, String])) }
      def self.build_corepack_env_variables
        registry_helper&.find_corepack_env_variables
      end

      sig { returns(T.nilable(RegistryHelper)) }
      def self.registry_helper
        files = dependency_files
        creds = credentials
        return nil if files.nil? || creds.nil?

        RegistryHelper.new(
          {
            npmrc: files.find { |f| f.name.end_with?(".npmrc") },
            yarnrc: files.find { |f| f.name.end_with?(".yarnrc") && !f.name.end_with?(".yarnrc.yml") },
            yarnrc_yml: files.find { |f| f.name.end_with?(".yarnrc.yml") }
          },
          creds
        )
      end
      private_class_method :registry_helper

      # Runs a package manager subprocess, attaching safe `error-context` (the subcommand, package manager
      # version and registry host) to a failure before re-raising it. The fingerprint is unchanged.
      sig do
        params(
          package_manager: String,
          command: String,
          env: T.nilable(T::Hash[String, String]),
          block: T.proc.returns(String)
        ).returns(String)
      end
      def self.with_subprocess_error_context(package_manager, command, env, &block)
        output = yield
        if VERSION_COMMANDS.include?(command)
          register_package_manager_version(package_manager, version_from_output(output))
        end
        output
      rescue SharedHelpers::HelperSubprocessFailed => e
        attach_subprocess_error_context(e, package_manager, command, env)
        raise
      end
      private_class_method :with_subprocess_error_context

      sig do
        params(
          error: SharedHelpers::HelperSubprocessFailed,
          package_manager: String,
          command: String,
          env: T.nilable(T::Hash[String, String])
        ).void
      end
      def self.attach_subprocess_error_context(error, package_manager, command, env)
        name, selector = package_manager.split("@", 2)
        SubprocessErrorContext.attach(
          error,
          package_manager: T.must(name),
          command: command,
          # An exact Corepack selector is the version that ran; otherwise use a version the same runnable name
          # (e.g. `pnpm@8`) printed for `-v` in this directory and project. Omitted when there is none.
          version: if SubprocessErrorContext.valid_version?(selector)
                     selector
                   else
                     package_manager_version_for(package_manager)
                   end,
          registry: env&.fetch(RegistryHelper::NPM_CONFIG_REGISTRY_ENV, nil) || registry_helper&.registry_url
        )
      rescue StandardError => e
        # Diagnostics must never replace the original failure.
        Dependabot.logger.warn("Could not attach subprocess error context (#{e.class})")
      end
      private_class_method :attach_subprocess_error_context

      sig do
        params(
          full_command: String,
          fingerprint: String,
          output_observer: CommandHelpers::OutputObserver,
          env: T.nilable(T::Hash[String, String]),
          package_manager: T.nilable(String)
        ).returns(String)
      end
      def self.run_corepack_shell_command(
        full_command,
        fingerprint:,
        output_observer:,
        env: nil,
        package_manager: nil
      )
        if output_observer
          return Dependabot::SharedHelpers.run_shell_command(
            full_command,
            fingerprint: fingerprint,
            output_observer: output_observer,
            env: node_env(env, package_manager: package_manager)
          ).strip
        end

        Dependabot::SharedHelpers.run_shell_command(
          full_command,
          fingerprint: fingerprint,
          env: node_env(env, package_manager: package_manager)
        ).strip
      end

      sig { params(error: StandardError).void }
      def self.raise_registry_error_if_not_found(error)
        if error.message.match?(/Response Code.*:.*404.*\(Not Found\)/) &&
           error.message.include?("The remote server failed to provide the requested resource")
          raise RegistryError.new(404, "The remote server failed to provide the requested resource")
        end
      end

      sig { params(error: StandardError, env: T.nilable(T::Hash[String, String])).returns(T::Boolean) }
      def self.retry_without_signature_verification?(error:, env:)
        return false unless env

        registry = env[RegistryHelper::COREPACK_NPM_REGISTRY_ENV]
        return false unless registry
        return false if default_npm_registry?(registry)
        return false unless error.message.include?(COREPACK_SIGNATURE_METADATA_ERROR)

        # Retry (disabling verification) only when no integrity keys are
        # configured. When a replaces-base registry's merged npm + registry keys
        # were fetched and set, a remaining signature failure is a genuine
        # integrity problem, so we fail closed rather than silently disabling
        # verification. If the keys could not be fetched they are left unset, and
        # this signature-stripping retry still applies as before.
        !env.key?(RegistryHelper::COREPACK_INTEGRITY_KEYS_ENV)
      end

      sig { params(registry: String).returns(T::Boolean) }
      def self.default_npm_registry?(registry)
        normalized_registry = RegistryHelper.normalize_registry_url(registry)
        normalized_registry == RegistryHelper::DEFAULT_NPM_REGISTRY
      end

      private_class_method :run_single_yarn_command

      sig { params(pnpm_lock: DependencyFile).returns(T.nilable(String)) }
      def self.pnpm_lockfile_version(pnpm_lock)
        match = T.must(pnpm_lock.content).match(/^lockfileVersion: ['"]?(?<version>[\d.]+)/)
        return match[:version] if match

        nil
      end

      sig { params(dependency_set: Dependabot::FileParsers::Base::DependencySet).returns(T::Array[Dependency]) }
      def self.dependencies_with_all_versions_metadata(dependency_set)
        dependency_set.dependencies.map do |dependency|
          dependency.metadata[:all_versions] = dependency_set.all_versions_for_name(dependency.name)
          dependency
        end
      end

      sig { params(name: String).returns(T::Boolean) }
      def self.corepack_supported_package_manager?(name)
        SUPPORTED_COREPACK_PACKAGE_MANAGERS.include?(name)
      end

      sig { params(scope: String).returns(String) }
      def self.normalize_npm_scope(scope)
        scope.start_with?("@") ? scope : "@#{scope}"
      end
    end
  end
end
