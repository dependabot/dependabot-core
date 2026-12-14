# typed: strong
# frozen_string_literal: true

require "dependabot/shared_helpers"
require "dependabot/ecosystem"
require "dependabot/npm_and_yarn/requirement"
require "dependabot/npm_and_yarn/version_selector"
require "dependabot/npm_and_yarn/registry_helper"
require "dependabot/npm_and_yarn/npm_package_manager"
require "dependabot/npm_and_yarn/yarn_package_manager"
require "dependabot/npm_and_yarn/pnpm_package_manager"
require "dependabot/npm_and_yarn/language"
require "dependabot/npm_and_yarn/constraint_helper"
require "dependabot/npm_and_yarn/shrinkwrap_compatibility"
require "dependabot/package/npm_package_manager_config"

module Dependabot
  module NpmAndYarn
    ECOSYSTEM = "npm_and_yarn"
    MANIFEST_FILENAME = "package.json"
    LERNA_JSON_FILENAME = "lerna.json"
    PACKAGE_MANAGER_VERSION_REGEX = /
      ^                        # Start of string
      (?<major>\d+)            # Major version (required, numeric)
      \.                       # Separator between major and minor versions
      (?<minor>\d+)            # Minor version (required, numeric)
      \.                       # Separator between minor and patch versions
      (?<patch>\d+)            # Patch version (required, numeric)
      (                        # Start pre-release section
        -(?<pre_release>[a-zA-Z0-9.]+) # Pre-release label (optional, alphanumeric or dot-separated)
      )?
      (                        # Start build metadata section
        \+(?<build>[a-zA-Z0-9.]+) # Build metadata (optional, alphanumeric or dot-separated)
      )?
      $                        # End of string
    /x # Extended mode for readability

    VALID_REQUIREMENT_CONSTRAINT = /
      ^                        # Start of string
      (?<operator>=|>|>=|<|<=|~>|\\^) # Allowed operators
      \s*                      # Optional whitespace
      (?<major>\d+)            # Major version (required)
      (\.(?<minor>\d+))?       # Minor version (optional)
      (\.(?<patch>\d+))?       # Patch version (optional)
      (                        # Start pre-release section
        -(?<pre_release>[a-zA-Z0-9.]+) # Pre-release label (optional)
      )?
      (                        # Start build metadata section
        \+(?<build>[a-zA-Z0-9.]+) # Build metadata (optional)
      )?
      $                        # End of string
    /x # Extended mode for readability

    MANIFEST_PACKAGE_MANAGER_KEY = "packageManager"
    MANIFEST_ENGINES_KEY = "engines"

    DEFAULT_PACKAGE_MANAGER = NpmPackageManager::NAME

    # Define a type alias for the expected class interface
    NpmAndYarnPackageManagerClassType = T.type_alias do
      T.any(
        T.class_of(Dependabot::NpmAndYarn::NpmPackageManager),
        T.class_of(Dependabot::NpmAndYarn::YarnPackageManager),
        T.class_of(Dependabot::NpmAndYarn::PNPMPackageManager)
      )
    end

    PACKAGE_MANAGER_CLASSES = T.let(
      {
        NpmPackageManager::NAME => NpmPackageManager,
        YarnPackageManager::NAME => YarnPackageManager,
        PNPMPackageManager::NAME => PNPMPackageManager
      }.freeze,
      T::Hash[String, NpmAndYarnPackageManagerClassType]
    )

    # Error malformed version number string
    ERROR_MALFORMED_VERSION_NUMBER = "Malformed version number"

    class PackageManagerDetector
      extend T::Sig
      extend T::Helpers

      sig do
        params(
          lockfiles: T::Hash[Symbol, T.nilable(Dependabot::DependencyFile)],
          config: Dependabot::Package::NpmPackageManagerConfig
        ).void
      end
      def initialize(lockfiles, config)
        @lockfiles = lockfiles
        @manifest_package_manager = T.let(config.package_manager, T.nilable(String))
        @engines = T.let(config.engines || {}, T::Hash[String, String])
      end

      # Returns npm, yarn, or pnpm based on the lockfiles, package.json, and engines
      # Defaults to npm if no package manager is detected
      sig { returns(String) }
      def detect_package_manager
        package_manager = name_from_lockfiles ||
                          name_from_package_manager_attr ||
                          name_from_engines

        if package_manager
          Dependabot.logger.info("Detected package manager: #{package_manager}")
        else
          package_manager = DEFAULT_PACKAGE_MANAGER
          Dependabot.logger.info("Default package manager used: #{package_manager}")
        end
        package_manager
      rescue StandardError => e
        Dependabot.logger.error("Error detecting package manager: #{e.message}")
        DEFAULT_PACKAGE_MANAGER
      end

      private

      sig { returns(T.nilable(String)) }
      def name_from_lockfiles
        PACKAGE_MANAGER_CLASSES.keys.map(&:to_s).find { |manager_name| @lockfiles[manager_name.to_sym] }
      end

      sig { returns(T.nilable(String)) }
      def name_from_package_manager_attr
        return unless @manifest_package_manager

        PACKAGE_MANAGER_CLASSES.keys.map(&:to_s).find do |manager_name|
          @manifest_package_manager.start_with?("#{manager_name}@")
        end
      end

      sig { returns(T.nilable(String)) }
      def name_from_engines
        PACKAGE_MANAGER_CLASSES.each_key do |manager_name|
          return manager_name if @engines[manager_name]
        end
        nil
      end
    end

    class PackageManagerHelper # rubocop:disable Metrics/ClassLength
      extend T::Sig
      extend T::Helpers

      sig do
        params(
          config: Dependabot::Package::NpmPackageManagerConfig,
          lockfiles: T::Hash[Symbol, T.nilable(Dependabot::DependencyFile)],
          registry_config_files: T::Hash[Symbol, T.nilable(Dependabot::DependencyFile)],
          credentials: T.nilable(T::Array[Dependabot::Credential])
        ).void
      end
      def initialize(config, lockfiles, registry_config_files, credentials)
        @lockfiles = lockfiles
        @registry_helper = T.let(
          RegistryHelper.new(registry_config_files, credentials),
          Dependabot::NpmAndYarn::RegistryHelper
        )
        @package_manager_detector = T.let(PackageManagerDetector.new(lockfiles, config), PackageManagerDetector)
        @manifest_package_manager = T.let(config.package_manager, T.nilable(String))
        @engines = T.let(config.engines, T.nilable(T::Hash[String, String]))

        @installed_versions = T.let({}, T::Hash[String, String])
        @registries = T.let({}, T::Hash[String, String])
        @corepack_env = T.let(nil, T.nilable(T::Hash[String, String]))

        @language = T.let(nil, T.nilable(Ecosystem::VersionManager))
        @language_requirement = T.let(nil, T.nilable(Requirement))
      end

      sig { returns(Ecosystem::VersionManager) }
      def package_manager
        package_manager_by_name(
          @package_manager_detector.detect_package_manager
        )
      end

      sig { returns(Ecosystem::VersionManager) }
      def language
        @language ||= Language.new(
          raw_version: Helpers.node_version,
          requirement: language_requirement
        )
      end

      sig { returns(T.nilable(Requirement)) }
      def language_requirement
        @language_requirement ||= find_engine_constraints_as_requirement(Language::NAME)
      end

      sig { params(name: String).returns(T.nilable(Requirement)) }
      def find_engine_constraints_as_requirement(name)
        Dependabot.logger.info("Processing engine constraints for #{name}")

        raw_constraint = raw_engine_constraint(name)
        return nil if raw_constraint.empty?

        constraint_groups = parse_constraint_groups(raw_constraint)
        if constraint_groups.nil?
          Dependabot.logger.warn(
            "Unrecognized constraint format for #{name}: #{raw_constraint}"
          )
          return nil
        end

        # A wildcard/latest branch translates to no constraints, which means
        # there is effectively no engine requirement.
        return nil if constraint_groups.any?(&:empty?)

        constraint_groups = constraint_groups.reject(&:empty?)

        return nil if constraint_groups.empty?

        parsed_constraints = constraint_groups.map { |group| group.join(" ") }.join(" || ")
        Dependabot.logger.info("Parsed constraints for #{name}: #{parsed_constraints}")

        requirement_for_group(constraint_groups, name)
      rescue StandardError => e
        Dependabot.logger.error("Error processing constraints for #{name}: #{e.message}")
        nil
      end

      sig { params(name: String).returns(String) }
      def raw_engine_constraint(name)
        return "" unless @engines

        @engines.fetch(name, "").strip
      end

      sig { params(raw_constraint: String).returns(T.nilable(T::Array[T::Array[String]])) }
      def parse_constraint_groups(raw_constraint)
        raw_constraint.split("||").map(&:strip).reject(&:empty?).map do |constraint_group|
          constraints = ConstraintHelper.extract_ruby_constraints(constraint_group)
          return nil if constraints.nil?

          expanded_constraints(constraints)
        end
      end

      sig { params(constraints: T::Array[String]).returns(T::Array[String]) }
      def expanded_constraints(constraints)
        constraints.flat_map do |constraint|
          parts = constraint.strip.split(/\s+/)
          if parts.length > 1 && parts.all? { |part| part.match?(ConstraintHelper::VALID_CONSTRAINT_REGEX) }
            parts
          else
            [constraint]
          end
        end
      end

      sig do
        params(
          constraint_groups: T::Array[T::Array[String]],
          name: String
        ).returns(Requirement)
      end
      def requirement_for_group(constraint_groups, name)
        requirements = constraint_groups.map { |constraints| Requirement.new(constraints) }
        fallback_requirement = T.must(requirements.first)

        current_version = current_engine_version(name)
        return fallback_requirement unless current_version

        matching_requirement = requirements.find { |requirement| requirement.satisfied_by?(current_version) }
        matching_requirement || fallback_requirement
      end

      sig { params(name: String).returns(T.nilable(Dependabot::Version)) }
      def current_engine_version(name)
        raw_version = if name == Language::NAME
                        Helpers.node_version
                      else
                        @installed_versions[name]
                      end

        return nil if raw_version.to_s.strip.empty?

        Version.new(raw_version)
      rescue StandardError
        nil
      end

      private :raw_engine_constraint,
              :parse_constraint_groups,
              :expanded_constraints,
              :requirement_for_group,
              :current_engine_version

      # rubocop:disable Metrics/CyclomaticComplexity
      # rubocop:disable Metrics/PerceivedComplexity
      sig { params(name: String).returns(T.nilable(T.any(Integer, String))) }
      def setup(name)
        reset_npm_version_selector(name)

        # we prioritize version mentioned in "packageManager" instead of "engines"
        # i.e. if { engines : "pnpm" : "6" } and { packageManager: "pnpm@6.0.2" },
        # we go for the specificity mentioned in packageManager (6.0.2)

        unless @manifest_package_manager&.start_with?("#{name}@") ||
               (@manifest_package_manager&.==name.to_s) ||
               @manifest_package_manager.nil?
          return
        end

        return package_manager.version.to_s if package_manager.deprecated? || package_manager.unsupported?

        if @engines && @manifest_package_manager.nil?
          # if "packageManager" doesn't exists in manifest file,
          # we check if we can extract "engines" information
          version = check_engine_version(name)

        elsif @manifest_package_manager&.==name.to_s
          # if "packageManager" is found but no version is specified (i.e. pnpm@1.2.3),
          # we check if we can get "engines" info to override default version
          version = check_engine_version(name) if @engines

        elsif @manifest_package_manager&.start_with?("#{name}@")
          # if "packageManager" info has version specification i.e. yarn@3.3.1
          # we go with the version in "packageManager"
          Dependabot.logger.info(
            "Found \"#{MANIFEST_PACKAGE_MANAGER_KEY}\" : \"#{@manifest_package_manager}\". " \
            "Skipped checking \"#{MANIFEST_ENGINES_KEY}\"."
          )
        end

        version ||= requested_version(name)

        if version
          raise_if_unsupported!(name, version.to_s)
          install(name, version)
        else
          version = guessed_version(name)

          if version
            raise_if_unsupported!(name, version.to_s)
            install(name, version.to_s) if should_install_guessed_version?(name, version)
          end
        end
        version
      end
      # rubocop:enable Metrics/CyclomaticComplexity
      # rubocop:enable Metrics/PerceivedComplexity

      sig { params(name: String, version: Integer).returns(T::Boolean) }
      def should_install_guessed_version?(name, version)
        return true if name == PNPMPackageManager::NAME

        # If an unpinned repository uses npm-shrinkwrap.json (which routes to npm 11 because
        # npm 12 dropped shrinkwrap support), install/activate npm 11 through Corepack so the
        # updater runs npm 11 rather than falling back to the image-local npm 12.
        name == NpmPackageManager::NAME && version == Helpers::NPM_V11
      end
      private :should_install_guessed_version?

      sig { params(name: String).returns(T.nilable(String)) }
      def detect_version(name)
        # Prioritize version mentioned in "packageManager" instead of "engines"
        if @manifest_package_manager&.start_with?("#{name}@")
          detected_version = @manifest_package_manager.split("@").last.to_s
        end

        # If "packageManager" has no version specified, check if we can extract "engines" information
        detected_version ||= check_engine_version(name) if detected_version.to_s.empty?

        # If neither "packageManager" nor "engines" have versions, infer version from lockfileVersion
        detected_version ||= guessed_version(name) if detected_version.to_s.empty?

        # Strip and validate version format
        detected_version_string = detected_version.to_s.strip

        # Ensure detected_version is neither "0" nor invalid format
        return if detected_version_string == "0" || !detected_version_string.match?(ConstraintHelper::VERSION_REGEX)

        detected_version_string
      end

      sig { params(name: T.nilable(String)).returns(Ecosystem::VersionManager) }
      def package_manager_by_name(name)
        Dependabot.logger.info("Resolving package manager for: #{name || 'default'}")

        name = ensure_valid_package_manager(name)
        package_manager_class = T.must(PACKAGE_MANAGER_CLASSES[name])

        detected_version = detect_version(name)

        # if we have a detected version, we check if it is deprecated or unsupported
        if detected_version
          package_manager = package_manager_class.new(
            detected_version: detected_version.to_s
          )
          return package_manager if package_manager.deprecated? || package_manager.unsupported?
        end

        installed_version = installed_version(name)
        Dependabot.logger.info("Installed version for #{name}: #{installed_version}")

        package_manager_requirement = find_engine_constraints_as_requirement(name)
        if package_manager_requirement
          Dependabot.logger.info("Version requirement for #{name}: #{package_manager_requirement}")
        else
          Dependabot.logger.info("No version requirement found for #{name}")
        end

        package_manager_class.new(
          detected_version: detected_version,
          raw_version: installed_version,
          requirement: package_manager_requirement
        )
      rescue ArgumentError => e
        raise DependencyFileNotParseable, e.message if e.message.include?(ERROR_MALFORMED_VERSION_NUMBER)

        raise
      rescue StandardError => e
        Dependabot.logger.error("Error resolving package manager for #{name || 'default'}: #{e.message}")
        raise
      end

      # Retrieve the installed version of the package manager by executing
      # the "corepack <name> -v" command and using the output.
      # If the output does not match the expected version format (PACKAGE_MANAGER_VERSION_REGEX),
      # fall back to the version inferred from the dependency files.
      sig { params(name: String).returns(String) }
      def installed_version(name)
        # Return the memoized version if it has already been computed
        return T.must(@installed_versions[name]) if @installed_versions.key?(name)

        # Attempt to get the installed version through the package manager version command
        @installed_versions[name] =
          Helpers.package_manager_version(runnable_package_manager_name(name), env: corepack_env)

        # If we can't get the installed version, we need to install the package manager and get the version
        unless @installed_versions[name]&.match?(PACKAGE_MANAGER_VERSION_REGEX)
          setup(name)
          @installed_versions[name] =
            Helpers.package_manager_version(runnable_package_manager_name(name), env: corepack_env)
        end

        # If we can't get the installed version or the version is invalid, we need to get inferred version
        unless @installed_versions[name]&.match?(PACKAGE_MANAGER_VERSION_REGEX)
          @installed_versions[name] = T.must(numeric_lockfile_version(name, @lockfiles[name.to_sym])).to_s
        end

        T.must(@installed_versions[name])
      end

      private

      # The name Corepack is asked to run. An unpinned pnpm with a lockfile older than the default pnpm reads runs
      # as the pnpm major that wrote it, so the reported version matches the one that updates the lockfile.
      sig { params(name: String).returns(String) }
      def runnable_package_manager_name(name)
        return name unless name == PNPMPackageManager::NAME

        lockfile = @lockfiles[name.to_sym]
        matching_major = Helpers.matching_pnpm_major(
          lockfile_version: lockfile&.content && Helpers.pnpm_lockfile_version(lockfile),
          package_manager_pin: @manifest_package_manager
        )
        matching_major ? "#{name}@#{matching_major}" : name
      end

      sig { params(name: String).void }
      def reset_npm_version_selector(name)
        Helpers.npm_version_selector = nil if name == NpmPackageManager::NAME
      end

      sig { params(name: String, version: String).void }
      def raise_if_unsupported!(name, version)
        ensure_shrinkwrap_supports!(name, version)
        return unless name == PNPMPackageManager::NAME
        return unless Version.new(version) < Version.new("7")

        supported_versions = PNPMPackageManager::SUPPORTED_VERSIONS.map { |v| "#{v}.*" }.join(", ")
        raise ToolVersionNotSupported.new(PNPMPackageManager::NAME.upcase, version, supported_versions)
      end

      sig { params(name: String, version: T.nilable(String)).void }
      def install(name, version)
        version = node_compatible_npm_version(name, version)
        return Helpers.fallback_to_local_version(name, env: corepack_env) if version.nil?

        Dependabot.logger.info("Installing \"#{name}@#{version}\"")

        begin
          Helpers.package_manager_install(name, version.to_s, env: corepack_env)
          Helpers.npm_version_selector = version.to_s if name == NpmPackageManager::NAME
        rescue SharedHelpers::HelperSubprocessFailed, RegistryError => e
          Dependabot.logger.error("Error installing #{name}@#{version}: #{e.message}")
          recover_from_failed_install(name, version.to_s)
        end
      end

      # An unpinned npm is installed at the newest major, which may not run on the Node.js chosen for the project.
      # Use the newest npm major that does, or the Node.js bundled npm when none is known to. Exact pins are kept.
      sig { params(name: String, version: T.nilable(String)).returns(T.nilable(String)) }
      def node_compatible_npm_version(name, version)
        return version unless name == NpmPackageManager::NAME
        return version if @manifest_package_manager&.start_with?("#{NpmPackageManager::NAME}@")

        requested_major = version.to_s.split(".").first.to_i
        return version unless requested_major.positive?

        major = Helpers.npm_major_for_node(requested_major, Helpers.node_version)
        return version if major == requested_major

        Dependabot.logger.info("npm #{version} does not support this Node.js version; using #{major || 'local'}")
        major&.to_s
      end
      private :node_compatible_npm_version

      # The image only caches npm's latest release plus the latest of each older major, so an exact npm pin
      # usually misses the cache. Stay on the pinned major rather than silently updating with the image's npm.
      sig { params(name: String, version: String).void }
      def recover_from_failed_install(name, version)
        return Helpers.fallback_to_local_version(name, env: corepack_env) unless name == NpmPackageManager::NAME

        major = version.split(".").first.to_s
        return if version != major && install_cached_major(name, major)

        Helpers.raise_unless_local_npm_major_matches!(version)
        Helpers.fallback_to_local_version(name, env: corepack_env)
      end
      private :recover_from_failed_install

      sig { params(name: String, major: String).returns(T::Boolean) }
      def install_cached_major(name, major)
        Helpers.package_manager_install(name, major, env: corepack_env)
        Helpers.npm_version_selector = major
        Dependabot.logger.info("Using cached \"#{name}@#{major}\" instead of the exact pin")
        true
      rescue SharedHelpers::HelperSubprocessFailed, RegistryError => e
        Dependabot.logger.error("Error installing #{name}@#{major}: #{e.message}")
        false
      end
      private :install_cached_major

      # Environment variables (e.g. COREPACK_NPM_REGISTRY) that point Corepack at
      # the configured private registry. Without these, Corepack reaches out to
      # the public npm registry, which fails when egress is restricted to a
      # private proxy such as Artifactory.
      sig { returns(T.nilable(T::Hash[String, String])) }
      def corepack_env
        env = @corepack_env ||= @registry_helper.find_corepack_env_variables

        env.empty? ? nil : env
      end

      sig { params(name: T.nilable(String)).returns(String) }
      def ensure_valid_package_manager(name)
        name = DEFAULT_PACKAGE_MANAGER if name.nil? || PACKAGE_MANAGER_CLASSES[name].nil?
        name
      end

      sig { params(name: String).returns(T.nilable(String)) }
      def requested_version(name)
        return unless @manifest_package_manager

        match = @manifest_package_manager.match(/^#{name}@(?<version>\d+.\d+.\d+)/)
        return unless match

        Dependabot.logger.info("Requested version #{match['version']}")
        match["version"]
      end

      sig { params(name: String).returns(T.nilable(Integer)) }
      def guessed_version(name)
        lockfile = @lockfiles[name.to_sym]
        return unless lockfile

        version = numeric_lockfile_version(name, lockfile)

        Dependabot.logger.info("Guessed version info \"#{name}\" : \"#{version}\"")

        version
      end

      sig { params(name: String).returns(T.nilable(String)) }
      def check_engine_version(name)
        return unless @engines

        version_selector = VersionSelector.new

        engine_versions = version_selector.setup(@engines, name, dependabot_versions(name))

        return if engine_versions.empty?

        version = shrinkwrap_compatible_version(name, engine_versions[name])
        Dependabot.logger.info("Returned (#{MANIFEST_ENGINES_KEY}) info \"#{name}\" : \"#{version}\"")
        version
      end

      sig { params(name: String, version: T.nilable(String)).returns(T.nilable(String)) }
      def shrinkwrap_compatible_version(name, version)
        return version unless version && name == NpmPackageManager::NAME && shrinkwrap_lockfile?(@lockfiles[:npm])

        ShrinkwrapCompatibility.engines_version(raw_engine_constraint(name), version)
      end
      private :shrinkwrap_compatible_version

      sig { params(name: String, version: String).void }
      def ensure_shrinkwrap_supports!(name, version)
        return unless name == NpmPackageManager::NAME && shrinkwrap_lockfile?(@lockfiles[:npm])

        ShrinkwrapCompatibility.ensure_pin_supported!(version)
      end
      private :ensure_shrinkwrap_supports!

      sig { params(name: String).returns(T.nilable(T::Array[Dependabot::Version])) }
      def dependabot_versions(name)
        case name
        when "npm"
          NpmPackageManager::SUPPORTED_VERSIONS
        when "yarn"
          YarnPackageManager::SUPPORTED_VERSIONS
        when "pnpm"
          PNPMPackageManager::SUPPORTED_VERSIONS
        end
      end

      sig do
        params(
          name: String,
          lockfile: T.nilable(Dependabot::DependencyFile)
        ).returns(T.nilable(Integer))
      end
      def numeric_lockfile_version(name, lockfile)
        case name
        when NpmPackageManager::NAME
          return Helpers::NPM_V11 if shrinkwrap_lockfile?(lockfile)

          Helpers.npm_version_numeric(lockfile)
        when YarnPackageManager::NAME
          Helpers.yarn_version_numeric(lockfile)
        when PNPMPackageManager::NAME
          Helpers.pnpm_version_numeric(lockfile)
        end
      end

      sig { params(lockfile: T.nilable(Dependabot::DependencyFile)).returns(T::Boolean) }
      def shrinkwrap_lockfile?(lockfile)
        lockfile&.name&.end_with?(NpmPackageManager::SHRINKWRAP_LOCKFILE_NAME) || false
      end
      private :shrinkwrap_lockfile?
    end
  end
end
