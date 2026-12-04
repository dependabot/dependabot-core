# typed: strict
# frozen_string_literal: true

require "toml-rb"
require "dependabot/dependency"
require "dependabot/file_parsers"
require "dependabot/file_parsers/base"
require "dependabot/file_parsers/base/dependency_set"
require "dependabot/shared_helpers"
require "dependabot/python/requirement"
require "dependabot/errors"
require "dependabot/experiments"
require "dependabot/python/language"
require "dependabot/python/name_normaliser"
require "dependabot/python/native_requirements_resolver"
require "dependabot/python/pip_compile_file_matcher"
require "dependabot/python/language_version_manager"
require "dependabot/python/package_manager"
require "dependabot/python/marker_evaluator"
require "dependabot/python/requirements_file_parser"

module Dependabot
  module Python
    class FileParser < Dependabot::FileParsers::Base # rubocop:disable Metrics/ClassLength
      extend T::Sig

      require_relative "file_parser/pyproject_document"
      require_relative "file_parser/poetry_lock"
      require_relative "file_parser/pep_dependency"
      require_relative "file_parser/pipfile_document"
      require_relative "file_parser/pipfile_lock_document"
      require_relative "file_parser/pipfile_files_parser"
      require_relative "file_parser/pyproject_files_parser"
      require_relative "file_parser/setup_file_parser"
      require_relative "file_parser/python_requirement_parser"

      DEPENDENCY_GROUP_KEYS = T.let(
        [
          {
            pipfile: "packages",
            lockfile: "default"
          },
          {
            pipfile: "dev-packages",
            lockfile: "develop"
          }
        ].freeze,
        T::Array[T::Hash[Symbol, String]]
      )
      # we use this placeholder version in case we are not able to detect any
      # PIP version from shell, we are ensuring that the actual update is not blocked
      # in any way if any metric collection exception start happening
      UNDETECTED_PACKAGE_MANAGER_VERSION = "0.0"

      # Marks the transitive pins security updates add, so version updates can leave them alone.
      SECURITY_PIN_COMMENT = "# Dependabot: security pin for a transitive dependency"

      sig { override.returns(T::Array[Dependabot::Dependency]) }
      def parse
        # TODO: setup.py from external dependencies is evaluated. Provide guards before removing this.
        raise Dependabot::UnexpectedExternalCode if @reject_external_code

        dependency_set = DependencySet.new

        dependency_set += pipenv_dependencies if pipfile
        dependency_set += pyproject_file_dependencies if pyproject
        dependency_set += requirement_dependencies if requirement_files.any?
        dependency_set += setup_file_dependencies if setup_file || setup_cfg_file
        # Added after the static read so it keeps each package's requirements, version and extras.
        dependency_set += DependencySet.new(native_dependencies)
        dependency_set += DependencySet.new(transitive_security_dependencies(dependency_set))

        dependency_set.dependencies
      end

      sig { override.returns(Ecosystem) }
      def ecosystem
        @ecosystem ||= T.let(
          Ecosystem.new(
            name: ECOSYSTEM,
            package_manager: package_manager,
            language: language
          ),
          T.nilable(Ecosystem)
        )
      end

      private

      sig { returns(Dependabot::Python::LanguageVersionManager) }
      def language_version_manager
        @language_version_manager ||= T.let(
          LanguageVersionManager.new(
            python_requirement_parser:
                                                    python_requirement_parser
          ),
          T.nilable(LanguageVersionManager)
        )
      end

      sig { returns(Dependabot::Python::FileParser::PythonRequirementParser) }
      def python_requirement_parser
        @python_requirement_parser ||= T.let(
          FileParser::PythonRequirementParser.new(
            dependency_files:
                                                     dependency_files
          ),
          T.nilable(FileParser::PythonRequirementParser)
        )
      end

      sig { returns(Ecosystem::VersionManager) }
      def package_manager
        @package_manager ||= T.let(detected_package_manager, T.nilable(Dependabot::Ecosystem::VersionManager))
      end

      sig { returns(Ecosystem::VersionManager) }
      def detected_package_manager
        setup_python_environment

        return PipenvPackageManager.new(T.must(detect_pipenv_version)) if detect_pipenv_version

        poetry_version = detect_poetry_version
        if poetry_version
          return PoetryPackageManager.new(
            poetry_version,
            requires_poetry_version_constraint
          )
        end

        return PipCompilePackageManager.new(T.must(detect_pipcompile_version)) if detect_pipcompile_version

        PipPackageManager.new(detect_pip_version)
      end

      # Detects the version of poetry. If the version cannot be detected, it returns nil
      sig { returns(T.nilable(String)) }
      def detect_poetry_version
        if poetry_files
          package_manager = PoetryPackageManager::NAME

          version = package_manager_version(package_manager)
                    .to_s.split("version ").last&.split(")")&.first

          log_if_version_malformed(package_manager, version)

          # makes sure we have correct version format returned
          version if version&.match?(/^\d+(?:\.\d+)*$/)
        end
      rescue StandardError
        nil
      end

      sig { returns(T.nilable(Dependabot::Python::Requirement)) }
      def requires_poetry_version_constraint
        return nil unless pyproject&.content

        parsed = TomlRB.parse(T.must(pyproject).content)
        constraint = parsed.dig("tool", "poetry", "requires-poetry")
        return nil unless constraint.is_a?(String) && !constraint.strip.empty?

        Dependabot::Python::Requirement.new(constraint.strip)
      rescue TomlRB::ParseError, TomlRB::ValueOverwriteError, Gem::Requirement::BadRequirementError
        nil
      end

      # Detects the version of pip-compile. If the version cannot be detected, it returns nil
      sig { returns(T.nilable(String)) }
      def detect_pipcompile_version
        if pipcompile_in_file
          package_manager = PipCompilePackageManager::NAME

          version = package_manager_version(package_manager)
                    .to_s.split("version ").last&.split(")")&.first

          log_if_version_malformed(package_manager, version)

          # makes sure we have correct version format returned
          version if version&.match?(/^\d+(?:\.\d+)*$/)
        end
      rescue StandardError
        nil
      end

      # Detects the version of pipenv. If the version cannot be detected, it returns nil
      sig { returns(T.nilable(String)) }
      def detect_pipenv_version
        if pipenv_files
          package_manager = PipenvPackageManager::NAME

          version = package_manager_version(package_manager)
                    .to_s.split("version ").last&.strip

          log_if_version_malformed(package_manager, version)

          # makes sure we have correct version format returned
          version if version&.match?(/^\d+(?:\.\d+)*$/)
        end
      rescue StandardError
        nil
      end

      # Detects the version of pip. If the version cannot be detected, it returns 0.0
      sig { returns(String) }
      def detect_pip_version
        package_manager = PipPackageManager::NAME

        version = package_manager_version(package_manager)
                  .split("from").first&.split("pip")&.last&.strip

        log_if_version_malformed(package_manager, version)

        version&.match?(/^\d+(?:\.\d+)*$/) ? version : UNDETECTED_PACKAGE_MANAGER_VERSION
      rescue StandardError
        nil
      end

      sig { params(package_manager: String).returns(T.any(String, T.untyped)) }
      def package_manager_version(package_manager)
        version_info = SharedHelpers.run_shell_command("pyenv exec #{package_manager} --version")
        Dependabot.logger.info("Package manager #{package_manager}, Info : #{version_info}")

        version_info
      rescue StandardError => e
        Dependabot.logger.error(e.message)
        nil
      end

      # setup python local setup on file parser stage
      sig { returns(T.nilable(String)) }
      def setup_python_environment
        language_version_manager.install_required_python

        SharedHelpers.run_shell_command("pyenv local #{language_version_manager.python_major_minor}")
      rescue StandardError => e
        Dependabot.logger.error(e.message)
        nil
      end

      sig { params(package_manager: String, version: String).returns(T::Boolean) }
      def log_if_version_malformed(package_manager, version)
        # logs warning if malformed version is found
        if version.match?(/^\d+(?:\.\d+)*$/)
          true
        else
          Dependabot.logger.warn("Detected #{package_manager} with malformed version #{version}")
          false
        end
      end

      sig { returns(String) }
      def python_raw_version
        language_version_manager.python_version
      end

      sig { returns(String) }
      def python_command_version
        language_version_manager.installed_version
      end

      sig { returns(T.nilable(Ecosystem::VersionManager)) }
      def language
        Language.new(
          detected_version: python_raw_version,
          raw_version: python_command_version
        )
      end

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      def requirement_files
        dependency_files.select { |f| f.name.end_with?(".txt", ".in") }
      end

      sig { returns(DependencySet) }
      def pipenv_dependencies
        @pipenv_dependencies ||= T.let(
          PipfileFilesParser.new(
            dependency_files:
                                                dependency_files
          ).dependency_set,
          T.nilable(DependencySet)
        )
      end

      sig { returns(DependencySet) }
      def pyproject_file_dependencies
        @pyproject_file_dependencies ||= T.let(
          PyprojectFilesParser.new(
            dependency_files:
                                                      dependency_files
          ).dependency_set,
          T.nilable(DependencySet)
        )
      end

      sig { returns(DependencySet) }
      def requirement_dependencies
        dependencies = DependencySet.new
        # If a requirement has a `<`, `<=` or '==' marker then updating it is
        # probably blocked. Ignore it.
        unblocked = parsed_requirement_files.reject { |dep| blocking_marker?(dep) }
        entries, constraints = split_constraints(unblocked)
        pins = constraint_pins(constraints)

        entries.each do |dep|
          name = dep.name
          file = dep.file
          version = dep.version || pins[NameNormaliser.normalise(name)]
          original_file = get_original_file(file)

          requirements =
            if original_file && pip_compile_file_matcher.lockfile_for_pip_compile_file?(original_file) then []
            else
              [declaration_requirement(dep)]
            end

          # PyYAML < 6.0 will cause `pip-compile` to fail due to incompatibility with Cython 3. Workaround it.
          SharedHelpers.run_shell_command("pyenv exec pip install cython<3.0") if old_pyyaml?(name, version)

          dependencies <<
            Dependency.new(
              name: NameNormaliser.normalise(name),
              version: version&.include?("*") ? nil : version,
              requirements: requirements,
              package_manager: "pip",
              metadata: extras_metadata(dep.extras)
            )
        end
        dependencies
      end

      # What pip would install for each requirements root, which the dependency grapher resolves before parsing.
      sig { returns(T::Array[Dependabot::Dependency]) }
      def native_dependencies
        T.cast(options.fetch(:native_dependencies, []), T::Array[Dependabot::Dependency])
      end

      # Security updates need what pip installs to reach transitive dependencies. Declared packages keep the static
      # read, as their updates rewrite the declaration.
      sig { params(declared: DependencySet).returns(T::Array[Dependabot::Dependency]) }
      def transitive_security_dependencies(declared)
        return [] unless T.cast(options[:security_updates_only], Object) == true
        return [] unless Dependabot::Experiments.enabled?(:pip_transitive_hoisting)
        return [] unless NativeRequirementsResolver.applicable?(dependency_files)

        NativeRequirementsResolver.new(
          dependency_files: dependency_files,
          credentials: credentials,
          requirements_file_result: requirements_file_result,
          language_version_manager: language_version_manager
        ).resolve.dependencies.reject { |dep| declared.dependency_for_name(dep.name) }
      end

      # Without roots every requirements file is parsed as its own manifest, so `-c` entries are kept as
      # requirements of the constraints file. From roots, they follow pip and only pin versions.
      sig do
        params(parsed: T::Array[RequirementsFileParser::Declaration])
          .returns(
            [
              T::Array[RequirementsFileParser::Declaration],
              T::Array[RequirementsFileParser::Declaration]
            ]
          )
      end
      def split_constraints(parsed)
        return [parsed, []] unless options[:requirement_roots]

        parsed.partition { |dep| !dep.constraint }
      end

      sig do
        params(
          constraints: T::Array[RequirementsFileParser::Declaration]
        ).returns(T::Hash[String, String])
      end
      def constraint_pins(constraints)
        constraints.each_with_object({}) do |dep, pins|
          version = dep.version
          pins[NameNormaliser.normalise(dep.name)] ||= version if version
        end
      end

      sig { params(dep: RequirementsFileParser::Declaration).returns(T::Hash[Symbol, T.untyped]) }
      def declaration_requirement(dep)
        requirement = T.let(
          {
            requirement: dep.requirement,
            file: Pathname.new(dep.file).cleanpath.to_path,
            source: nil,
            groups: group_from_filename(dep.file)
          },
          T::Hash[Symbol, T.untyped]
        )
        requirement[:metadata] = { security_pin: true } if security_pin?(dep)
        requirement
      end

      sig { params(dep: RequirementsFileParser::Declaration).returns(T::Boolean) }
      def security_pin?(dep)
        return false unless Dependabot::Experiments.enabled?(:pip_transitive_hoisting)

        lines = get_original_file(dep.file)&.content&.lines || []
        lines[(dep.source.start_line - 1)...dep.source.end_line]&.any? do |line|
          line.include?(SECURITY_PIN_COMMENT)
        end || false
      end

      sig { params(name: T.nilable(String), version: T.nilable(String)).returns(T::Boolean) }
      def old_pyyaml?(name, version)
        major_version = version&.split(".")&.first
        return false unless major_version

        name == "pyyaml" && major_version < "6"
      end

      sig { params(filename: String).returns(T::Array[String]) }
      def group_from_filename(filename)
        if filename.include?("dev") then ["dev-dependencies"]
        else
          ["dependencies"]
        end
      end

      sig { params(dep: RequirementsFileParser::Declaration).returns(T::Boolean) }
      def blocking_marker?(dep)
        marker = dep.markers
        return false if marker.nil? || marker == "None"

        version = python_raw_version

        if marker.match?(/\bpython(?:_full)?_version\b/)
          !marker_evaluator.marker_satisfied?(marker: marker, python_version: version)
        else
          return true if marker.include?("<")
          return false if marker.include?(">")

          dep.requirement&.include?("<") || false
        end
      end

      sig { returns(MarkerEvaluator) }
      def marker_evaluator
        @marker_evaluator ||= T.let(
          MarkerEvaluator.new(non_python_markers_satisfied: true),
          T.nilable(MarkerEvaluator)
        )
      end

      sig { returns(DependencySet) }
      def setup_file_dependencies
        @setup_file_dependencies ||= T.let(
          SetupFileParser.new(dependency_files: dependency_files)
                                              .dependency_set,
          T.nilable(DependencySet)
        )
      end

      sig { returns(T::Array[RequirementsFileParser::Declaration]) }
      def parsed_requirement_files
        requirements = requirements_file_result.declarations.reject do |declaration|
          declaration.local || declaration.editable
        end
        check_requirements(requirements)
        requirements
      end

      sig { params(requirements: T::Array[RequirementsFileParser::Declaration]).void }
      def check_requirements(requirements)
        requirements.each do |dep|
          requirement = dep.requirement
          next unless requirement

          Python::Requirement.new(requirement.split(","))
        rescue Gem::Requirement::BadRequirementError => e
          raise Dependabot::DependencyFileNotEvaluatable, e.message
        end
      end

      sig { returns(T::Boolean) }
      def pipcompile_in_file
        requirement_files.any? { |f| f.name.end_with?(PipCompilePackageManager::MANIFEST_FILENAME) }
      end

      sig { returns(T::Boolean) }
      def pipenv_files
        dependency_files.any? { |f| f.name == PipenvPackageManager::LOCKFILE_FILENAME }
      end

      sig { returns(T.nilable(TrueClass)) }
      def poetry_files
        true if get_original_file(PoetryPackageManager::LOCKFILE_NAME)
      end

      sig { returns(RequirementsFileParser::Result) }
      def requirements_file_result
        @requirements_file_result ||= T.let(
          RequirementsFileParser.new(dependency_files: dependency_files).parse,
          T.nilable(RequirementsFileParser::Result)
        )
      end

      sig { params(name: String, extras: T::Array[String]).returns(String) }
      def normalised_name(name, extras = [])
        NameNormaliser.normalise_including_extras(name, extras)
      end

      sig { params(extras: T::Array[String]).returns(T::Hash[Symbol, String]) }
      def extras_metadata(extras)
        return {} if extras.empty?

        { extras: extras.join(",") }
      end

      sig { override.returns(T.untyped) }
      def check_required_files
        filenames = dependency_files.map(&:name)
        return if filenames.any? { |name| name.end_with?(".txt", ".in") }
        return if pipfile
        return if pyproject
        return if setup_file
        return if setup_cfg_file

        raise "Missing required files!"
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def pipfile
        @pipfile ||= T.let(get_original_file("Pipfile"), T.nilable(Dependabot::DependencyFile))
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def pipfile_lock
        @pipfile_lock ||= T.let(get_original_file("Pipfile.lock"), T.nilable(Dependabot::DependencyFile))
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def pyproject
        @pyproject ||= T.let(get_original_file("pyproject.toml"), T.nilable(Dependabot::DependencyFile))
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def poetry_lock
        @poetry_lock ||= T.let(get_original_file("poetry.lock"), T.nilable(Dependabot::DependencyFile))
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def setup_file
        @setup_file ||= T.let(get_original_file("setup.py"), T.nilable(Dependabot::DependencyFile))
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def setup_cfg_file
        @setup_cfg_file ||= T.let(get_original_file("setup.cfg"), T.nilable(Dependabot::DependencyFile))
      end

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      def pip_compile_files
        @pip_compile_files ||= T.let(dependency_files.select { |f| f.name.end_with?(".in") }, T.nilable(T::Array[Dependabot::DependencyFile]))
      end

      sig { returns(Dependabot::Python::PipCompileFileMatcher) }
      def pip_compile_file_matcher
        @pip_compile_file_matcher ||= T.let(
          PipCompileFileMatcher.new(pip_compile_files),
          T.nilable(Dependabot::Python::PipCompileFileMatcher)
        )
      end
    end
  end
end

Dependabot::FileParsers.register("pip", Dependabot::Python::FileParser)
