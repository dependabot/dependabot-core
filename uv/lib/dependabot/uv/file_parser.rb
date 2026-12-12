# typed: strict
# frozen_string_literal: true

require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/file_parsers"
require "dependabot/file_parsers/base"
require "dependabot/file_parsers/base/dependency_set"
require "dependabot/shared_helpers"
require "dependabot/uv/requirement"
require "dependabot/uv/requirement_parser"
require "dependabot/errors"
require "dependabot/uv/language"
require "dependabot/uv/native_helpers"
require "dependabot/uv/name_normaliser"
require "dependabot/uv/requirements_file_matcher"
require "dependabot/uv/language_version_manager"
require "dependabot/uv/package_manager"
require "dependabot/uv/lockfile_document"
require "dependabot/uv/sources_table"
require "dependabot/python/file_parser/pep_dependency"
require "dependabot/python/marker_evaluator"

module Dependabot
  module Uv
    class FileParser < Dependabot::FileParsers::Base
      extend T::Sig

      require_relative "file_parser/pyproject_files_parser"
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
      REQUIREMENT_FILE_EVALUATION_ERRORS = %w(
        InstallationError RequirementsFileParseError InvalidMarker
        InvalidRequirement ValueError RecursionError
      ).freeze

      # we use this placeholder version in case we are not able to detect any
      # uv version from shell, we are ensuring that the actual update is not blocked
      # in any way if any metric collection exception start happening
      UNDETECTED_PACKAGE_MANAGER_VERSION = "0.0"

      sig { override.returns(T::Array[Dependency]) }
      def parse
        dependency_set = DependencySet.new

        dependency_set += pyproject_file_dependencies if pyproject
        dependency_set += uv_lock_file_dependencies
        dependency_set += requirement_dependencies if requirement_files.any?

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

      sig { override.params(command: String).returns(String) }
      def run_in_parsed_context(command)
        SharedHelpers.in_a_temporary_directory do
          dependency_files.each do |file|
            path = file.name
            FileUtils.mkdir_p(Pathname.new(path).dirname)
            File.write(path, file.content)
          end

          setup_python_environment

          SharedHelpers.run_shell_command(command, allow_unsafe_shell_command: true)
        end
      end

      # Normalize dependency names to match the PyPI index normalization
      sig { params(name: String, extras: T::Array[String]).returns(String) }
      def self.normalize_dependency_name(name, extras = [])
        NameNormaliser.normalise_including_extras(name, extras)
      end

      private

      sig { returns(LanguageVersionManager) }
      def language_version_manager
        @language_version_manager ||= T.let(
          LanguageVersionManager.new(
            python_requirement_parser:
                                                    python_requirement_parser
          ),
          T.nilable(LanguageVersionManager)
        )
      end

      sig { returns(FileParser::PythonRequirementParser) }
      def python_requirement_parser
        @python_requirement_parser ||= T.let(
          PythonRequirementParser.new(
            dependency_files: dependency_files
          ),
          T.nilable(PythonRequirementParser)
        )
      end

      sig { returns(Ecosystem::VersionManager) }
      def package_manager
        @package_manager ||= T.let(detected_package_manager, T.nilable(Ecosystem::VersionManager))
      end

      sig { returns(Ecosystem::VersionManager) }
      def detected_package_manager
        PackageManager.new(T.must(detect_uv_version))
      end

      sig { returns(T.nilable(String)) }
      def detect_uv_version
        version = uv_version.to_s.split("version ").last&.split(")")&.first

        log_if_version_malformed("uv", version)

        version if version&.match?(/^\d+(?:\.\d+)*$/)
      rescue StandardError
        nil
      end

      sig { returns(T.any(String, T.untyped)) }
      def uv_version
        version_info = SharedHelpers.run_shell_command("pyenv exec uv --version")
        Dependabot.logger.info("Package manager uv, Info : #{version_info}")

        version_info.match(/\d+(?:\.\d+)*/)&.to_s
      rescue StandardError => e
        Dependabot.logger.error(e.message)
        nil
      end

      sig { returns(T.nilable(String)) }
      def setup_python_environment
        language_version_manager.install_required_python

        SharedHelpers.run_shell_command("pyenv local #{language_version_manager.python_major_minor}")
      rescue StandardError => e
        Dependabot.logger.error(e.message)
        nil
      end

      sig { params(package_manager: String, version: String).void }
      def log_if_version_malformed(package_manager, version)
        return if version.match?(/^\d+(?:\.\d+)*$/)

        Dependabot.logger.warn("Detected #{package_manager} with malformed version #{version}")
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

      sig { returns(T::Array[DependencyFile]) }
      def requirement_files
        dependency_files.select { |f| f.name.end_with?(".txt", ".in") }
      end

      sig { returns(T::Array[DependencyFile]) }
      def uv_lock_files
        dependency_files.select { |f| f.name == "uv.lock" }
      end

      sig { returns(DependencySet) }
      def uv_lock_file_dependencies
        dependency_set = DependencySet.new

        uv_lock_files.each do |file|
          document = LockfileDocument.from_file(file)
          workspace_members = document.workspace_members.map { |name| normalised_name(name) }
          workspace_manifests = [pyproject, *pyproject_files_parser.workspace_member_pyproject_files].compact
          sources_by_file = source_tables_for(workspace_manifests)

          document.each_dependency do |package|
            name = normalised_name(package.name)
            # The project and its workspace packages are built from a checkout, with no index
            # release to update to. Path dependencies are still reported, as they are from manifests.
            next if package.project_source

            if package.local_source
              next if workspace_members.include?(name)
              next if SourcesTable.workspace_checkout?(
                workspace_manifests,
                package.name,
                package.source_path,
                file,
                sources_by_file
              )
            end

            dependency_set << Dependency.new(
              name: name,
              version: package.version,
              requirements: [], # Lock files don't contain requirements
              package_manager: "uv"
            )
          end
        rescue StandardError => e
          Dependabot.logger.warn("Error parsing uv.lock: #{e.message}")
        end

        dependency_set
      end

      sig do
        params(manifests: T::Array[DependencyFile])
          .returns(T::Hash[DependencyFile, T::Hash[String, Object]])
      end
      def source_tables_for(manifests)
        tables = T.let({}.compare_by_identity, T::Hash[DependencyFile, T::Hash[String, Object]])
        manifests.each { |manifest| tables[manifest] = SourcesTable.cached_sources(manifest, source_tables) }
        tables
      end

      sig { returns(T::Hash[DependencyFile, T::Hash[String, Object]]) }
      def source_tables
        @source_tables ||= T.let({}.compare_by_identity, T.nilable(T::Hash[DependencyFile, T::Hash[String, Object]]))
      end

      sig { returns(DependencySet) }
      def pyproject_file_dependencies
        @pyproject_file_dependencies ||= T.let(
          pyproject_files_parser.dependency_set,
          T.nilable(DependencySet)
        )
      end

      sig { returns(FileParser::PyprojectFilesParser) }
      def pyproject_files_parser
        @pyproject_files_parser ||= T.let(
          PyprojectFilesParser.new(dependency_files: dependency_files, source_tables: source_tables),
          T.nilable(PyprojectFilesParser)
        )
      end

      sig { returns(DependencySet) }
      def requirement_dependencies
        dependencies = DependencySet.new
        parsed_requirement_files.each do |dep|
          next if blocking_marker?(dep)

          name = dep.name
          file = dep.file
          version = dep.version
          original_file = get_original_file(file)

          requirements =
            if original_file && requirements_in_file_matcher.compiled_file?(original_file) then []
            else
              [{
                requirement: dep.requirement,
                file: Pathname.new(file).cleanpath.to_path,
                source: nil,
                groups: group_from_filename(file)
              }]
            end

          # PyYAML < 6.0 will cause `pip-compile` to fail due to incompatibility with Cython 3. Workaround it. PR #8189
          SharedHelpers.run_shell_command("pyenv exec pip install cython<3.0") if old_pyyaml?(name, version)

          dependencies <<
            Dependency.new(
              name: normalised_name(name, dep.extras),
              version: version&.include?("*") ? nil : version,
              requirements: requirements,
              package_manager: "uv"
            )
        end
        dependencies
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

      sig { params(dep: Dependabot::Python::FileParser::PepDependency).returns(T::Boolean) }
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

      sig { returns(Dependabot::Python::MarkerEvaluator) }
      def marker_evaluator
        @marker_evaluator ||= T.let(
          Dependabot::Python::MarkerEvaluator.new(non_python_markers_satisfied: true),
          T.nilable(Dependabot::Python::MarkerEvaluator)
        )
      end

      sig { returns(T::Array[Dependabot::Python::FileParser::PepDependency]) }
      def parsed_requirement_files
        SharedHelpers.in_a_temporary_directory do
          write_temporary_dependency_files

          result = SharedHelpers.run_helper_subprocess(
            command: "pyenv exec python3 #{NativeHelpers.python_helper_path}",
            function: "parse_requirements",
            args: [Dir.pwd]
          )

          requirements = Dependabot::Python::FileParser::PepDependency.from_requirements_helper_result(result)
          check_requirements(requirements)
          requirements
        end
      rescue SharedHelpers::HelperSubprocessFailed => e
        evaluation_errors = REQUIREMENT_FILE_EVALUATION_ERRORS
        raise unless e.message.start_with?(*evaluation_errors)

        raise DependencyFileNotEvaluatable, e.message
      end

      sig { params(requirements: T::Array[Dependabot::Python::FileParser::PepDependency]).void }
      def check_requirements(requirements)
        requirements.each do |dep|
          requirement = dep.requirement
          next unless requirement

          Requirement.new(requirement.split(","))
        rescue Gem::Requirement::BadRequirementError => e
          raise DependencyFileNotEvaluatable, e.message
        end
      end

      sig { returns(T::Array[DependencyFile]) }
      def write_temporary_dependency_files
        dependency_files
          .reject { |f| f.name == ".python-version" }
          .reject { |f| skip_for_requirements_parsing?(f) }
          .each do |file|
            path = file.name
            FileUtils.mkdir_p(Pathname.new(path).dirname)
            File.write(path, remove_imports(file))
          end
      end

      # The `parse_requirements` Python helper globs every `*.txt` and `*.in`
      # file in the working directory and asks pip to parse each one. Skip
      # writing `.txt`/`.in` support files (e.g. a `LICENSE.txt` pulled in via
      # PEP 621 `project.license.file`) whose contents don't look like a pip
      # requirements file, so they aren't misparsed as requirements.
      sig { params(file: DependencyFile).returns(T::Boolean) }
      def skip_for_requirements_parsing?(file)
        return false unless file.support_file?
        return false unless file.name.end_with?(".txt", ".in")

        content = file.content
        return false unless content&.valid_encoding?
        return false if File.basename(file.name).match?(/requirements/i)

        !content.lines.all? do |line|
          stripped = line.strip
          stripped.empty? ||
            stripped.start_with?("#", "-r ", "-c ", "-e ", "--") ||
            line.match?(RequirementParser::VALID_REQ_TXT_REQUIREMENT)
        end
      end

      sig { params(file: T.untyped).returns(T.untyped) }
      def remove_imports(file)
        return file.content if file.path.end_with?(".tar.gz", ".whl", ".zip")

        file.content.lines
            .reject { |l| l.match?(/^['"]?(?<path>\..*?)(?=\[|#|'|"|$)/) }
            .reject { |l| l.match?(/^(?:-e)\s+['"]?(?<path>.*?)(?=\[|#|'|"|$)/) }
            .join
      end

      sig { params(name: String, extras: T::Array[String]).returns(String) }
      def normalised_name(name, extras = [])
        FileParser.normalize_dependency_name(name, extras)
      end

      sig { override.returns(T.untyped) }
      def check_required_files
        filenames = dependency_files.map(&:name)
        return if filenames.any? { |name| name.end_with?(".txt", ".in") }
        return if pyproject

        raise "Missing required files!"
      end

      sig { returns(T.nilable(DependencyFile)) }
      def pyproject
        @pyproject ||= T.let(get_original_file("pyproject.toml"), T.nilable(DependencyFile))
      end

      sig { returns(T::Array[DependencyFile]) }
      def requirements_in_files
        dependency_files.select { |f| f.name.end_with?(".in") }
      end

      sig { returns(RequiremenstFileMatcher) }
      def requirements_in_file_matcher
        @requirements_in_file_matcher ||= T.let(
          RequiremenstFileMatcher.new(requirements_in_files),
          T.nilable(RequiremenstFileMatcher)
        )
      end
    end
  end
end

Dependabot::FileParsers.register("uv", Dependabot::Uv::FileParser)
