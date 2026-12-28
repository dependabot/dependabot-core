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

        LOAD_FILE_EXTENSIONS = %w(.bzl .scl).freeze
        EXTENSION_FILE_EXTENSIONS = %w(.bzl).freeze

        class TraversalState
          extend T::Sig

          sig { void }
          def initialize
            @visited_paths = T.let(Set.new, T::Set[String])
            @fetched_files = T.let({}, T::Hash[String, T.nilable(DependencyFile)])
            @package_directories = T.let(Set.new, T::Set[String])
            @file_packages = T.let({}, T::Hash[String, String])
          end

          sig { returns(T::Set[String]) }
          attr_reader :visited_paths, :package_directories

          sig { returns(T::Hash[String, T.nilable(DependencyFile)]) }
          attr_reader :fetched_files

          sig { returns(T::Hash[String, String]) }
          attr_reader :file_packages
        end

        sig do
          params(
            source_file: DependencyFile,
            fetcher: FileFetcher,
            local_repo_names: T::Array[String],
            traversal_state: TraversalState
          ).void
        end
        def initialize(source_file:, fetcher:, local_repo_names: [], traversal_state: TraversalState.new)
          @source_file = source_file
          @fetcher = fetcher
          @local_repo_names = local_repo_names
          @traversal_state = traversal_state
        end

        sig { returns(T::Array[DependencyFile]) }
        def fetch_bzl_files
          content = T.must(source_file.content)
          bzl_file_paths = extract_bzl_file_paths(content)
          bzl_file_paths += extract_bzl_load_dependencies(content, source_file.name)
          fetch_bzl_files_recursively(bzl_file_paths)
        end

        sig { returns(T::Set[String]) }
        def package_directories
          traversal_state.package_directories
        end

        private

        sig { returns(DependencyFile) }
        attr_reader :source_file

        sig { returns(FileFetcher) }
        attr_reader :fetcher

        sig { returns(TraversalState) }
        attr_reader :traversal_state

        sig { returns(T::Array[String]) }
        attr_reader :local_repo_names

        # Fetches .bzl files recursively, following their load() dependencies.
        sig { params(paths: T::Array[String]).returns(T::Array[DependencyFile]) }
        def fetch_bzl_files_recursively(paths)
          files = T.let([], T::Array[DependencyFile])

          paths.each do |path|
            next if traversal_state.visited_paths.include?(path)

            traversal_state.visited_paths.add(path)
            fetched_file = if traversal_state.fetched_files.key?(path)
                             traversal_state.fetched_files[path]
                           else
                             traversal_state.fetched_files[path] = fetcher.send(:fetch_file_if_present, path)
                           end
            next unless fetched_file

            files << fetched_file

            if LOAD_FILE_EXTENSIONS.include?(File.extname(path))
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
          package_dir = traversal_state.file_packages.fetch(file_path, File.dirname(file_path))
          package_dir = "" if package_dir == "."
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
          parser = FileParser::StarlarkParser.new(content, include_nested_calls: true)
          parser.parse_function_calls.filter_map do |function_call|
            next unless function_names.include?(function_call.name)

            label = function_call.positional_arguments.first
            next unless label.is_a?(String)

            reference = PathConverter.local_label_to_paths(
              label,
              context_dir: context_dir,
              local_repo_names: local_repo_names
            )
            next unless reference

            path, package_dir = reference
            allowed_extensions = function_names == ["load"] ? LOAD_FILE_EXTENSIONS : EXTENSION_FILE_EXTENSIONS
            next unless allowed_extensions.include?(File.extname(path))

            traversal_state.file_packages[path] = package_dir
            package_directories.add(package_dir)
            path
          end
        end
      end
    end
  end
end
