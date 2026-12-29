# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/dependency_file"
require "dependabot/file_parsers/base"
require "dependabot/bundler/file_updater/gemspec_sanitizer"
require "dependabot/bundler/package_manager"
require "dependabot/bundler/helpers"

module Dependabot
  module Bundler
    class FileParser < Dependabot::FileParsers::Base
      class FilePreparer
        extend T::Sig

        sig { params(dependency_files: T::Array[Dependabot::DependencyFile]).void }
        def initialize(dependency_files:)
          @dependency_files = dependency_files
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def prepared_dependency_files
          files = gemspecs.compact.map do |file|
            DependencyFile.new(
              name: file.name,
              content: sanitize_gemspec_content(T.must(file.content)),
              directory: file.directory,
              support_file: file.support_file?
            )
          end

          files + [
            gemfile,
            *evaled_gemfiles,
            lockfile,
            ruby_version_file,
            tool_versions_file,
            ruby_file_version_file,
            *imported_ruby_files,
            *specification_files,
            *Helpers.yaml_support_files(dependency_files)
          ].compact
        end

        private

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        attr_reader :dependency_files

        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def gemfile
          dependency_files.find { |f| f.name == "Gemfile" } ||
            dependency_files.find { |f| f.name == "gems.rb" }
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def evaled_gemfiles
          dependency_files
            .reject { |f| f.name.end_with?(".gemspec") }
            .reject { |f| f.name.end_with?(".specification") }
            .reject { |f| f.name.end_with?(".lock") }
            .reject { |f| f.name == "Gemfile" }
            .reject { |f| f.name == "gems.rb" }
            .reject { |f| f.name == "gems.locked" }
            .reject(&:support_file?)
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def specification_files
          dependency_files.select { |f| f.name.end_with?(".specification") }
        end

        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def lockfile
          dependency_files.find { |f| f.name == "Gemfile.lock" } ||
            dependency_files.find { |f| f.name == "gems.locked" }
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def gemspecs
          dependency_files.select { |f| f.name.end_with?(".gemspec") }
        end

        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def ruby_version_file
          dependency_files.find { |f| f.name == ".ruby-version" }
        end

        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def tool_versions_file
          dependency_files.find { |f| f.name == ".tool-versions" }
        end

        # Returns the custom Ruby version file specified by `ruby file:` in the Gemfile
        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def ruby_file_version_file
          filename = ruby_file_version_filename
          return unless filename

          dependency_files.find { |f| f.name == filename }
        end

        sig { returns(T.nilable(String)) }
        def ruby_file_version_filename
          content = gemfile&.content
          return unless content

          match = content.match(/^\s*ruby\s+file:\s*['"]([^'"]+)['"]/)
          filename = match&.captures&.first
          return unless filename

          pathname = Pathname.new(filename).cleanpath
          return unless pathname.relative?
          return if pathname.to_s.start_with?("..")

          pathname.to_s
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def imported_ruby_files
          dependency_files
            .select { |f| f.name.end_with?(".rb") }
            .reject { |f| f.name == "gems.rb" }
        end

        sig { params(gemspec_content: String).returns(String) }
        def sanitize_gemspec_content(gemspec_content)
          # No need to set the version correctly - this is just an update
          # check so we're not going to persist any changes to the lockfile.
          FileUpdater::GemspecSanitizer
            .new(replacement_version: "0.0.1")
            .rewrite(gemspec_content)
        end
      end
    end
  end
end
