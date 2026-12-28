# typed: strict
# frozen_string_literal: true

require "dependabot/shared_helpers"
require "dependabot/python/file_parser"
require "dependabot/python/file_parser/pipfile_lock_document"
require "dependabot/python/subprocess_error_context"
require "sorbet-runtime"

module Dependabot
  module Python
    class PipenvRunner
      extend T::Sig

      sig do
        params(
          dependency: T.nilable(Dependabot::Dependency),
          lockfile: T.nilable(Dependabot::DependencyFile),
          language_version_manager: LanguageVersionManager,
          dependency_files: T.nilable(T::Array[Dependabot::DependencyFile]),
          repo_contents_path: T.nilable(String),
          credentials: T::Array[Dependabot::Credential]
        )
          .void
      end
      def initialize(
        dependency:,
        lockfile:,
        language_version_manager:,
        dependency_files: nil,
        repo_contents_path: nil,
        credentials: []
      )
        @dependency = dependency
        @lockfile = lockfile
        @language_version_manager = language_version_manager
        @dependency_files = dependency_files
        @repo_contents_path = repo_contents_path
        @credentials = credentials
      end

      sig { params(constraint: T.nilable(String)).returns(String) }
      def run_upgrade(constraint)
        constraint = "" if constraint == "*"

        # Build the full package specification with extras
        extras_spec = extras_specification
        package_spec = "#{dependency_name}#{extras_spec}#{constraint}"

        command = "pyenv exec pipenv upgrade --verbose #{package_spec}"
        command << " --dev" if lockfile_section == "develop"

        run(command, fingerprint: "pyenv exec pipenv upgrade --verbose <dependency_name><extras><constraint>")
      end

      sig { params(constraint: T.nilable(String)).returns(T.nilable(String)) }
      def run_upgrade_and_fetch_version(constraint)
        run_upgrade(constraint)

        updated_lockfile = FileParser::PipfileLockDocument.from_json(File.read("Pipfile.lock"), context: "Pipfile.lock")
        section = lockfile_section
        return unless section

        updated_lockfile.version_for(section, dependency_name)&.gsub(/^==/, "")
      end

      # Called by Python::DependencyGrapher.
      sig { returns(String) }
      def run_pipenv_graph
        SharedHelpers.in_a_temporary_repo_directory(base_directory, repo_contents_path) do
          File.write(".python-version", language_version_manager.python_major_minor)
          write_temporary_dependency_files
          language_version_manager.install_required_python
          run_command("pyenv exec pipenv sync --dev", fingerprint: "pyenv exec pipenv sync --dev")
          run_command("pyenv exec pipenv graph --json", fingerprint: "pyenv exec pipenv graph --json")
        end
      end

      sig { params(command: String, fingerprint: T.nilable(String)).returns(String) }
      def run(command, fingerprint: nil)
        run_command(
          "pyenv local #{language_version_manager.python_major_minor}",
          fingerprint: "pyenv local <python_major_minor>"
        )

        run_command(command, fingerprint: fingerprint)
      end

      private

      sig { returns(T.nilable(Dependabot::Dependency)) }
      attr_reader :dependency

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      attr_reader :lockfile

      sig { returns(LanguageVersionManager) }
      attr_reader :language_version_manager

      sig { returns(T.nilable(T::Array[Dependabot::DependencyFile])) }
      attr_reader :dependency_files

      sig { returns(T.nilable(String)) }
      attr_reader :repo_contents_path

      sig { returns(T::Array[Dependabot::Credential]) }
      attr_reader :credentials

      sig { returns(Dependabot::Dependency) }
      def current_dependency
        T.must(dependency)
      end

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      def write_temporary_dependency_files
        T.must(dependency_files)
         .reject { |f| f.name == ".python-version" }
         .each do |file|
          path = file.name
          FileUtils.mkdir_p(Pathname.new(path).dirname)
          File.write(path, file.content)
        end
      end

      sig { returns(String) }
      def base_directory
        dependency_files&.first&.directory || "/"
      end

      sig { returns(String) }
      def extras_specification
        extras = dependency_extras
        return "" if extras.nil? || extras.empty?

        "[#{extras.join(',')}]"
      end

      sig { returns(T.nilable(T::Array[String])) }
      def dependency_extras
        return unless lockfile&.content

        section = lockfile_section
        original_lockfile.extras_for(section, dependency_name) if section
      end

      sig { returns(FileParser::PipfileLockDocument) }
      def original_lockfile
        file = T.must(lockfile)
        @original_lockfile ||= T.let(
          FileParser::PipfileLockDocument.from_json(T.must(file.content), context: file.path),
          T.nilable(FileParser::PipfileLockDocument)
        )
      end

      sig { params(command: String, fingerprint: T.nilable(String)).returns(String) }
      def run_command(command, fingerprint: nil)
        SharedHelpers.run_shell_command(command, env: pipenv_env_variables, fingerprint: fingerprint)
      rescue SharedHelpers::HelperSubprocessFailed => e
        SubprocessErrorContext.attach(
          e,
          command: command,
          dependency_files: dependency_files || [lockfile].compact,
          credentials: credentials
        )
        raise
      end

      sig { returns(T.nilable(String)) }
      def lockfile_section
        if current_dependency.requirements.any?
          T.must(T.must(current_dependency.requirements.first).groups).first&.to_s
        else
          transitive_lockfile_section
        end
      end

      sig { returns(T.nilable(String)) }
      def transitive_lockfile_section
        sections = Python::FileParser::DEPENDENCY_GROUP_KEYS.filter_map do |keys|
          section = keys.fetch(:lockfile)
          section if original_lockfile.dependency?(section, dependency_name)
        end

        original_version = current_dependency.previous_version || current_dependency.version
        sections.find do |section|
          original_lockfile.version_for(section, dependency_name)&.gsub(/^===?/, "") == original_version
        end || sections.first
      end

      sig { returns(String) }
      def dependency_name
        current_dependency.metadata_string(:original_name) || current_dependency.name
      end

      sig { returns(T::Hash[String, String]) }
      def pipenv_env_variables
        {
          "PIPENV_YES" => "true",        # Install new Python ver if needed
          "PIPENV_MAX_RETRIES" => "3",   # Retry timeouts
          "PIPENV_NOSPIN" => "1",        # Don't pollute logs with spinner
          "PIPENV_TIMEOUT" => "600",     # Set install timeout to 10 minutes
          "PIP_DEFAULT_TIMEOUT" => "60", # Set pip timeout to 1 minute
          "COLUMNS" => "250"             # Avoid line wrapping
        }
      end
    end
  end
end
