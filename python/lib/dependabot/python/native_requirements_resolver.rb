# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "sorbet-runtime"

require "dependabot/credential"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/experiments"
require "dependabot/logger"
require "dependabot/shared_helpers"
require "dependabot/python/language_version_manager"
require "dependabot/python/name_normaliser"
require "dependabot/python/package_manager"
require "dependabot/python/pip_compile_file_matcher"
require "dependabot/python/pip_dry_run"
require "dependabot/python/requirements_file_parser"

module Dependabot
  module Python
    # Resolves each requirements root with pip, so callers see what a root installs rather than only what its
    # files declare. Roots pip can't resolve fall over to the static read.
    class NativeRequirementsResolver
      extend T::Sig

      HASHED_REASON = "hashed requirements"

      # Compiled pip-compile output already lists everything installed, and Pipenv and Poetry have their own locks.
      sig { params(dependency_files: T::Array[Dependabot::DependencyFile]).returns(T::Boolean) }
      def self.applicable?(dependency_files)
        return false unless Dependabot::Experiments.enabled?(:pip_dry_run_parser)

        names = dependency_files.map(&:name)
        return false if names.include?(PipenvPackageManager::MANIFEST_FILENAME)
        return false if names.include?(PoetryPackageManager::LOCKFILE_NAME)

        requirement_files = dependency_files.select { |file| file.name.end_with?(".txt", ".in") }
        matcher = PipCompileFileMatcher.new(requirement_files.select { |file| file.name.end_with?(".in") })
        requirement_files.any? && requirement_files.none? { |file| matcher.lockfile_for_pip_compile_file?(file) }
      end

      class FallOver < T::ImmutableStruct
        const :files, T::Array[String]
        const :reason, String
        # Hashed roots are never resolved, so their static read is the expected result rather than a loss.
        const :incomplete, T::Boolean
      end

      class Result < T::ImmutableStruct
        const :dependencies, T::Array[Dependabot::Dependency]
        const :fall_overs, T::Array[FallOver]
      end

      sig do
        params(
          dependency_files: T::Array[Dependabot::DependencyFile],
          credentials: T::Array[Dependabot::Credential],
          requirements_file_result: RequirementsFileParser::Result,
          language_version_manager: LanguageVersionManager
        ).void
      end
      def initialize(dependency_files:, credentials:, requirements_file_result:, language_version_manager:)
        @dependency_files = dependency_files
        @credentials = credentials
        @requirements_file_result = requirements_file_result
        @language_version_manager = language_version_manager
        @pip_dry_run = T.let(
          PipDryRun.new(dependency_files: dependency_files, credentials: credentials),
          PipDryRun
        )
      end

      sig { returns(Result) }
      def resolve
        dependencies = T.let([], T::Array[Dependabot::Dependency])
        fall_overs = T.let([], T::Array[FallOver])

        requirements_file_result.components.each do |component|
          # Support files only help another manifest parse, so resolving them as roots would report packages
          # nothing installs.
          next if component.files.all? { |path| support_file?(path) }

          fall_over = ineligible(component)
          if fall_over
            fall_overs << fall_over
            next
          end

          component.roots.reject { |root| support_file?(root) }.each do |root|
            dependencies.concat(resolve_root(root))
          rescue SharedHelpers::HelperSubprocessFailed => e
            fall_overs << FallOver.new(files: [root], reason: failure_reason(e), incomplete: true)
          end
        end

        fall_overs.each do |fall_over|
          Dependabot.logger.info(
            "pip resolution fell over to static parsing for #{fall_over.files.join(', ')}: #{fall_over.reason}"
          )
        end

        Result.new(dependencies: dependencies, fall_overs: fall_overs)
      end

      private

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      attr_reader :dependency_files

      sig { returns(T::Array[Dependabot::Credential]) }
      attr_reader :credentials

      sig { returns(RequirementsFileParser::Result) }
      attr_reader :requirements_file_result

      sig { returns(LanguageVersionManager) }
      attr_reader :language_version_manager

      sig { returns(PipDryRun) }
      attr_reader :pip_dry_run

      sig { params(component: RequirementsFileParser::Component).returns(T.nilable(FallOver)) }
      def ineligible(component)
        reason = ineligible_reason(component)
        return unless reason

        FallOver.new(files: component.files, reason: reason, incomplete: reason != HASHED_REASON)
      end

      sig { params(component: RequirementsFileParser::Component).returns(T.nilable(String)) }
      def ineligible_reason(component)
        return "partial requirements graph (#{component.reasons.join(', ')})" unless component.complete?
        return "no root requirements file" if component.roots.empty?

        declaration_reason(component) || index_reason(component)
      end

      sig { params(component: RequirementsFileParser::Component).returns(T.nilable(String)) }
      def declaration_reason(component)
        declarations = requirements_file_result.declarations.select { |d| component.files.include?(d.file) }
        return HASHED_REASON if declarations.any? { |d| d.hashes.any? }
        return "editable requirements" if declarations.any?(&:editable)

        "local requirements" if declarations.any?(&:local)
      end

      sig { params(component: RequirementsFileParser::Component).returns(T.nilable(String)) }
      def index_reason(component)
        return if pip_dry_run.index_configuration_supported?(component)

        "index configuration can't be resolved with the job's credentials"
      end

      sig { params(root: String).returns(T::Array[Dependabot::Dependency]) }
      def resolve_root(root)
        SharedHelpers.in_a_temporary_directory do
          SharedHelpers.with_git_configured(credentials: credentials) do
            write_dependency_files
            language_version_manager.install_required_python
            pip_dry_run.run(root).map { |entry| installed_dependency(entry) }
          end
        end
      end

      sig { void }
      def write_dependency_files
        dependency_files.each do |file|
          next unless file.content

          FileUtils.mkdir_p(File.dirname(file.name))
          File.write(file.name, file.content)
        end
        File.write(".python-version", language_version_manager.python_major_minor)
      end

      sig { params(entry: Object).returns(Dependabot::Dependency) }
      def installed_dependency(entry)
        metadata = entry.is_a?(Hash) ? T.let(entry["metadata"], Object) : nil
        name = metadata.is_a?(Hash) ? T.let(metadata["name"], Object) : nil
        version = metadata.is_a?(Hash) ? T.let(metadata["version"], Object) : nil
        unless name.is_a?(String) && version.is_a?(String)
          raise PipDryRun::InvalidPipReport, "pip report install metadata must contain a name and version"
        end

        Dependabot::Dependency.new(
          name: NameNormaliser.normalise(name),
          version: version,
          requirements: [],
          package_manager: "pip"
        )
      end

      sig { params(error: SharedHelpers::HelperSubprocessFailed).returns(String) }
      def failure_reason(error)
        return "pip timed out" if error.is_a?(PipDryRun::TimedOut)

        case error.message
        when /ResolutionImpossible/ then "pip could not find compatible versions"
        when /No matching distribution found/ then "pip could not find a matching distribution"
        when /metadata-generation-failed|subprocess-exited-with-error/ then "a package failed to build"
        else "pip failed"
        end
      end

      sig { params(path: String).returns(T::Boolean) }
      def support_file?(path)
        dependency_files.any? { |file| Pathname.new(file.name).cleanpath.to_path == path && file.support_file? }
      end
    end
  end
end
