# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/credential"
require "dependabot/error_report_context"
require "dependabot/notices"

module Dependabot
  module FileUpdaters
    class Base
      extend T::Sig
      extend T::Helpers

      abstract!

      sig { returns(T::Array[Dependabot::Dependency]) }
      attr_reader :dependencies

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      attr_reader :dependency_files

      sig { returns(T.nilable(String)) }
      attr_reader :repo_contents_path

      sig { returns(T::Array[Dependabot::Credential]) }
      attr_reader :credentials

      sig { returns(T::Hash[Symbol, T.anything]) }
      attr_reader :options

      sig do
        params(
          dependencies: T::Array[Dependabot::Dependency],
          dependency_files: T::Array[Dependabot::DependencyFile],
          credentials: T::Array[Dependabot::Credential],
          repo_contents_path: T.nilable(String),
          options: T::Hash[Symbol, T.anything]
        ).void
      end
      def initialize(dependencies:, dependency_files:, credentials:, repo_contents_path: nil, options: {})
        @dependencies = dependencies
        @dependency_files = dependency_files
        @repo_contents_path = repo_contents_path
        @credentials = credentials
        @options = options

        check_required_files
      end

      sig { overridable.returns(T::Array[::Dependabot::DependencyFile]) }
      def updated_dependency_files
        raise NotImplementedError
      end

      sig { overridable.returns(T::Array[Dependabot::Notice]) }
      def notices
        []
      end

      # Group members are updated separately, so a later update may undo an earlier one.
      # Return the first dependency whose update is missing from the final files,
      # or nil to accept the group.
      sig do
        overridable.params(
          updated_dependencies: T::Array[Dependabot::Dependency],
          original_files: T::Array[Dependabot::DependencyFile],
          updated_files: T::Array[Dependabot::DependencyFile]
        ).returns(T.nilable(Dependabot::Dependency))
      end
      def self.find_unapplied_group_update(updated_dependencies:, original_files:, updated_files:); end

      private

      sig { overridable.void }
      def check_required_files
        raise NotImplementedError
      end

      sig { params(filename: String).returns(T.nilable(Dependabot::DependencyFile)) }
      def get_original_file(filename)
        dependency_files.find { |f| f.name == filename }
      end

      sig { params(file: Dependabot::DependencyFile).returns(T::Boolean) }
      def file_changed?(file)
        dependencies.any? { |dep| requirement_changed?(file, dep) }
      end

      sig { params(file: Dependabot::DependencyFile, dependency: Dependabot::Dependency).returns(T::Boolean) }
      def requirement_changed?(file, dependency)
        changed_requirements = dependency.requirements - T.must(dependency.previous_requirements)

        changed_requirements.any? { |f| f.file == file.name }
      end

      sig { params(file: Dependabot::DependencyFile, content: String).returns(Dependabot::DependencyFile) }
      def updated_file(file:, content:)
        updated_file = file.dup
        updated_file.content = content
        updated_file
      end

      # Builds the error raised when an update unexpectedly changes no files, with the
      # dependency and file names attached as `error-context` to help debug it.
      sig { params(message: String, context: T::Hash[Symbol, T.anything]).returns(RuntimeError) }
      def no_files_changed_error(message, context = {})
        error = RuntimeError.new(message)
        Dependabot::ErrorReportContext.attach(
          error,
          {
            dependency_names: dependencies.map(&:name),
            dependency_files: dependency_files.map(&:name)
          }.merge(context)
        )
        error
      end
    end
  end
end
