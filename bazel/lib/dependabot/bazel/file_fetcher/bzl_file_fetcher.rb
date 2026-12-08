# typed: strict
# frozen_string_literal: true

require "dependabot/bazel/file_fetcher"
require "dependabot/bazel/file_parser/starlark_parser"
require "sorbet-runtime"

module Dependabot
  module Bazel
    class FileFetcher < Dependabot::FileFetchers::Base
      # Fetches .bzl files and their dependencies recursively.
      # Handles load() statements to build a complete dependency graph.
      class BzlFileFetcher
        extend T::Sig

        sig do
          params(
            source_file: DependencyFile,
            fetcher: FileFetcher
          ).void
        end
        def initialize(source_file:, fetcher:)
          @source_file = source_file
          @fetcher = fetcher
          @visited_bzl_files = T.let(Set.new, T::Set[String])
          @package_directories = T.let(Set.new, T::Set[String])
          @file_packages = T.let({}, T::Hash[String, String])
        end

        sig { returns(T::Set[String]) }
        attr_reader :package_directories

        sig { returns(T::Array[DependencyFile]) }
        def fetch_bzl_files
          content = T.must(source_file.content)
          bzl_file_paths = extract_bzl_file_paths(content)
          bzl_file_paths += extract_bzl_load_dependencies(content, source_file.name)
          fetch_bzl_files_recursively(bzl_file_paths)
        end

        private

        sig { returns(DependencyFile) }
        attr_reader :source_file

        sig { returns(FileFetcher) }
        attr_reader :fetcher

        sig { returns(T::Set[String]) }
        attr_reader :visited_bzl_files

        # Fetches .bzl files recursively, following their load() dependencies.
        sig { params(paths: T::Array[String]).returns(T::Array[DependencyFile]) }
        def fetch_bzl_files_recursively(paths)
          files = T.let([], T::Array[DependencyFile])

          paths.each do |path|
            next if visited_bzl_files.include?(path)

            fetched_file = fetcher.send(:fetch_file_if_present, path)
            next unless fetched_file

            files << fetched_file
            visited_bzl_files.add(path)

            if path.end_with?(".bzl")
              bzl_deps = extract_bzl_load_dependencies(fetched_file.content, path)
              files += fetch_bzl_files_recursively(bzl_deps)
            end
          end

          files
        end

        # Extracts .bzl file paths from use_extension() and use_repo_rule() calls.
        # These labels resolve from the module root, including in included MODULE files.
        sig { params(content: String).returns(T::Array[String]) }
        def extract_bzl_file_paths(content)
          extract_label_paths(content, %w(use_extension use_repo_rule), context_dir: "")
        end

        # Extracts .bzl file dependencies from load() statements.
        # Relative labels resolve within the source label's package, not the file's directory.
        # External Bazel repositories (@repo//...) are excluded since those files
        # exist in different repositories, not the current one being analyzed.
        sig { params(content: String, file_path: String).returns(T::Array[String]) }
        def extract_bzl_load_dependencies(content, file_path)
          package_dir = @file_packages.fetch(file_path, File.dirname(file_path))
          extract_label_paths(content, ["load"], context_dir: package_dir)
        end

        sig do
          params(
            content: String,
            function_names: T::Array[String],
            context_dir: String
          ).returns(T::Array[String])
        end
        def extract_label_paths(content, function_names, context_dir:)
          FileParser::StarlarkParser.new(content).parse_function_calls.filter_map do |function_call|
            next unless function_names.include?(function_call.name)

            label = function_call.positional_arguments.first
            next unless label.is_a?(String)

            reference = PathConverter.local_label_to_paths(label, context_dir: context_dir)
            next unless reference

            path, package_dir = reference
            next unless path.end_with?(".bzl")

            @file_packages[path] = package_dir
            package_directories.add(package_dir)
            path
          end
        end
      end
    end
  end
end
