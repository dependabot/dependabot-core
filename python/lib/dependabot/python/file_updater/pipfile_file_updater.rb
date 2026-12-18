# typed: strict
# frozen_string_literal: true

require "open3"
require "dependabot/dependency"
require "dependabot/python/requirement_parser"
require "dependabot/python/file_parser/python_requirement_parser"
require "dependabot/python/file_parser/pipfile_lock_document"
require "dependabot/python/file_updater"
require "dependabot/python/language_version_manager"
require "dependabot/shared_helpers"
require "dependabot/python/native_helpers"
require "dependabot/python/pipenv_runner"
require "sorbet-runtime"

module Dependabot
  module Python
    class FileUpdater
      class PipfileFileUpdater
        extend T::Sig

        require_relative "pipfile_preparer"
        require_relative "pipfile_manifest_updater"
        require_relative "setup_file_sanitizer"

        DEPENDENCY_TYPES = %w(packages dev-packages).freeze

        sig { returns(T::Array[Dependabot::Dependency]) }
        attr_reader :dependencies

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        attr_reader :dependency_files

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig { returns(T.nilable(String)) }
        attr_reader :repo_contents_path

        # rubocop:disable Metrics/AbcSize
        sig do
          params(
            dependencies: T::Array[Dependabot::Dependency],
            dependency_files: T::Array[Dependabot::DependencyFile],
            credentials: T::Array[Dependabot::Credential],
            repo_contents_path: T.nilable(String)
          ).void
        end
        def initialize(dependencies:, dependency_files:, credentials:, repo_contents_path:)
          @dependencies = dependencies
          @dependency_files = dependency_files
          @credentials = credentials
          @repo_contents_path = repo_contents_path
          @updated_pipfile_content = T.let(nil, T.nilable(String))
          @updated_lockfile_content = T.let(nil, T.nilable(String))
          @updated_generated_files = T.let(nil, T.nilable(T::Hash[Symbol, String]))
          @pipfile = T.let(nil, T.nilable(Dependabot::DependencyFile))
          @lockfile = T.let(nil, T.nilable(Dependabot::DependencyFile))
          @setup_files = T.let(nil, T.nilable(T::Array[Dependabot::DependencyFile]))
          @setup_cfg_files = T.let(nil, T.nilable(T::Array[Dependabot::DependencyFile]))
          @requirements_files = T.let(nil, T.nilable(T::Array[Dependabot::DependencyFile]))
          @updated_dependency_files = T.let(nil, T.nilable(T::Array[Dependabot::DependencyFile]))
          @updated_pipfile_content = T.let(nil, T.nilable(String))
          @parsed_lockfile = T.let(nil, T.nilable(FileParser::PipfileLockDocument))
          @pipenv_runner = T.let(nil, T.nilable(PipenvRunner))
          @language_version_manager = T.let(nil, T.nilable(LanguageVersionManager))
          @sanitized_setup_file_content = T.let({}, T::Hash[String, String])
          @python_requirement_parser = T.let(nil, T.nilable(FileParser::PythonRequirementParser))
        end

        # rubocop:enable Metrics/AbcSize

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def updated_dependency_files
          @updated_dependency_files ||= fetch_updated_dependency_files
        end

        private

        sig { returns(T.nilable(Dependabot::Dependency)) }
        def dependency
          # For now, we'll only ever be updating a single dependency
          dependencies.first
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def fetch_updated_dependency_files
          updated_files = []

          if pipfile&.content != updated_pipfile_content
            updated_files <<
              updated_file(file: T.must(pipfile), content: T.must(updated_pipfile_content))
          end

          if lockfile
            raise "Expected Pipfile.lock to change!" if lockfile&.content == updated_lockfile_content

            updated_files <<
              updated_file(file: T.must(lockfile), content: updated_lockfile_content)
          end

          updated_files += updated_generated_requirements_files
          updated_files
        end

        sig { returns(T.nilable(String)) }
        def updated_pipfile_content
          @updated_pipfile_content ||=
            PipfileManifestUpdater.new(
              dependencies: dependencies,
              manifest: T.must(pipfile)
            ).updated_manifest_content
        end

        sig { returns(String) }
        def updated_lockfile_content
          @updated_lockfile_content ||=
            updated_generated_files.fetch(:lockfile)
        end

        sig { returns(T::Boolean) }
        def generate_updated_requirements_files?
          return true if generated_requirements_files("default").any?

          generated_requirements_files("develop").any?
        end

        sig { params(type: String).returns(T::Array[Dependabot::DependencyFile]) }
        def generated_requirements_files(type)
          return [] unless lockfile

          pipfile_lock_deps = parsed_lockfile.dependency_names(type).sort
          return [] unless pipfile_lock_deps.any?

          regex = RequirementParser::INSTALL_REQ_WITH_REQUIREMENT

          # Find any requirement files that list the same dependencies as
          # the (old) Pipfile.lock. Any such files were almost certainly
          # generated using `pipenv requirements`
          requirements_files.select do |req_file|
            deps = []
            req_file.content&.scan(regex) { deps << Regexp.last_match }
            deps = deps.map { |m| m[:name] }
            deps.sort == pipfile_lock_deps
          end
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def updated_generated_requirements_files
          updated_files = []

          generated_requirements_files("default").each do |file|
            next if file.content == updated_req_content

            updated_files <<
              updated_file(file: file, content: updated_req_content)
          end

          generated_requirements_files("develop").each do |file|
            next if file.content == updated_dev_req_content

            updated_files <<
              updated_file(file: file, content: updated_dev_req_content)
          end

          updated_files
        end

        sig { returns(String) }
        def updated_req_content
          updated_generated_files.fetch(:requirements_txt)
        end

        sig { returns(String) }
        def updated_dev_req_content
          updated_generated_files.fetch(:dev_requirements_txt)
        end

        sig { returns(String) }
        def prepared_pipfile_content
          content = updated_pipfile_content
          content = add_private_sources(content.to_s)
          content = update_python_requirement(content)
          content = update_ssl_requirement(content, updated_pipfile_content.to_s)

          content
        end

        sig { params(pipfile_content: String).returns(String) }
        def update_python_requirement(pipfile_content)
          PipfilePreparer
            .new(pipfile: pipfile_with_content(pipfile_content))
            .update_python_requirement(language_version_manager.python_major_minor)
        end

        sig { params(pipfile_content: String, parsed_file: String).returns(String) }
        def update_ssl_requirement(pipfile_content, parsed_file)
          Python::FileUpdater::PipfilePreparer
            .new(pipfile: pipfile_with_content(pipfile_content))
            .update_ssl_requirement(pipfile_with_content(parsed_file))
        end

        sig { params(pipfile_content: String).returns(String) }
        def add_private_sources(pipfile_content)
          PipfilePreparer
            .new(pipfile: pipfile_with_content(pipfile_content))
            .replace_sources(credentials)
        end

        sig { params(content: String).returns(Dependabot::DependencyFile) }
        def pipfile_with_content(content)
          file = T.must(pipfile).dup
          file.content = content
          file
        end

        sig { returns(T::Hash[Symbol, String]) }
        def updated_generated_files
          return @updated_generated_files if @updated_generated_files

          metadata = parsed_lockfile.preserved_metadata
          @updated_generated_files =
            SharedHelpers.in_a_temporary_repo_directory(T.must(dependency_files.first).directory, repo_contents_path) do
              SharedHelpers.with_git_configured(credentials: credentials) do
                write_temporary_dependency_files(prepared_pipfile_content)
                install_required_python

                pipenv_runner&.run_upgrade("==#{dependency&.version}")

                result = { lockfile: File.read("Pipfile.lock") }
                result[:lockfile] = post_process_lockfile(result[:lockfile], metadata: metadata)

                # Generate updated requirement.txt entries, if needed.
                if generate_updated_requirements_files?
                  generate_updated_requirements_files

                  result[:requirements_txt] = File.read("req.txt")
                  result[:dev_requirements_txt] = File.read("dev-req.txt")
                end

                result
              end
            end
        end

        sig do
          params(
            updated_lockfile_content: String,
            metadata: FileParser::PipfileLockDocument::PreservedMetadata
          ).returns(String)
        end
        def post_process_lockfile(updated_lockfile_content, metadata:)
          file = updated_file(file: T.must(lockfile), content: updated_lockfile_content)
          metadata = parsed_lockfile.metadata_with_updated_sources(
            metadata: metadata,
            updated_lockfile: FileParser::PipfileLockDocument.from_file(file),
            current_sources: FileParser::PipfileDocument.from_file(T.must(pipfile)).sources
          )
          FileParser::PipfileLockDocument.from_file(file).restored_content(
            metadata: metadata,
            checksum: pipfile_hash_for(updated_pipfile_content.to_s)
          )
        end

        sig { returns(Integer) }
        def generate_updated_requirements_files
          req_content = run_pipenv_command(
            "pyenv exec pipenv requirements"
          )
          File.write("req.txt", req_content)

          dev_req_content = run_pipenv_command(
            "pyenv exec pipenv requirements --dev"
          )
          File.write("dev-req.txt", dev_req_content)
        end

        sig { params(command: String).returns(String) }
        def run_command(command)
          SharedHelpers.run_shell_command(command)
        end

        sig { params(command: String).returns(String) }
        def run_pipenv_command(command)
          T.must(pipenv_runner).run(command)
        end

        sig { params(pipfile_content: Object).returns(Integer) }
        def write_temporary_dependency_files(pipfile_content)
          dependency_files.each do |file|
            path = file.name
            FileUtils.mkdir_p(Pathname.new(path).dirname)
            File.write(path, file.content)
          end

          # Overwrite the .python-version with updated content
          File.write(".python-version", language_version_manager.python_major_minor)

          setup_files.each do |file|
            path = file.name
            FileUtils.mkdir_p(Pathname.new(path).dirname)
            File.write(path, sanitized_setup_file_content(file))
          end

          setup_cfg_files.each do |file|
            path = file.name
            FileUtils.mkdir_p(Pathname.new(path).dirname)
            File.write(path, "[metadata]\nname = sanitized-package\n")
          end

          # Overwrite the pipfile with updated content
          File.write("Pipfile", pipfile_content)
        end

        sig { returns(T.nilable(String)) }
        def install_required_python
          # Initialize a git repo to appease pip-tools
          begin
            run_command("git init") if setup_files.any?
          rescue Dependabot::SharedHelpers::HelperSubprocessFailed
            nil
          end

          language_version_manager.install_required_python
        end

        sig { params(file: Dependabot::DependencyFile).returns(String) }
        def sanitized_setup_file_content(file)
          cached = @sanitized_setup_file_content[file.name]
          return cached if cached

          @sanitized_setup_file_content[file.name] =
            SetupFileSanitizer
            .new(setup_file: file, setup_cfg: setup_cfg(file))
            .sanitized_content
        end

        sig { params(file: Dependabot::DependencyFile).returns(T.nilable(Dependabot::DependencyFile)) }
        def setup_cfg(file)
          dependency_files.find do |f|
            f.name == file.name.sub(/\.py$/, ".cfg")
          end
        end

        sig { params(pipfile_content: String).returns(String) }
        def pipfile_hash_for(pipfile_content)
          SharedHelpers.in_a_temporary_directory do |dir|
            File.write(File.join(dir, "Pipfile"), pipfile_content)
            result = SharedHelpers.run_helper_subprocess(
              command: "pyenv exec python3 #{NativeHelpers.python_helper_path}",
              function: "get_pipfile_hash",
              args: [dir.to_s]
            )
            next result if result.is_a?(String)

            raise SharedHelpers::HelperSubprocessFailed.new(
              message: "get_pipfile_hash result must be a string",
              error_class: "TypeError",
              error_context: { function: "get_pipfile_hash" }
            )
          end
        end

        sig { params(file: Dependabot::DependencyFile, content: String).returns(Dependabot::DependencyFile) }
        def updated_file(file:, content:)
          updated_file = file.dup
          updated_file.content = content
          updated_file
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
              python_requirement_parser: python_requirement_parser, highest_for_major_version: true
            )
        end

        sig { returns(T.nilable(PipenvRunner)) }
        def pipenv_runner
          @pipenv_runner ||=
            PipenvRunner.new(
              dependency: T.must(dependency),
              lockfile: lockfile,
              language_version_manager: language_version_manager,
              dependency_files: dependency_files,
              credentials: credentials
            )
        end

        sig { returns(FileParser::PipfileLockDocument) }
        def parsed_lockfile
          @parsed_lockfile ||= FileParser::PipfileLockDocument.from_file(T.must(lockfile))
        end

        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def pipfile
          @pipfile ||= dependency_files.find { |f| f.name == "Pipfile" }
        end

        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def lockfile
          @lockfile ||= dependency_files.find { |f| f.name == "Pipfile.lock" }
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def setup_files
          dependency_files.select { |f| f.name.end_with?("setup.py") }
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def setup_cfg_files
          dependency_files.select { |f| f.name.end_with?("setup.cfg") }
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def requirements_files
          dependency_files.select { |f| f.name.end_with?(".txt") }
        end
      end
    end
  end
end
