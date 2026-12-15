# typed: strict
# frozen_string_literal: true

require "dependabot/bazel/file_fetcher"
require "dependabot/bazel/file_parser/starlark_parser"
require "dependabot/bazel/file_fetcher/path_converter"
require "sorbet-runtime"

module Dependabot
  module Bazel
    class FileFetcher < Dependabot::FileFetchers::Base
      # Extracts file and directory paths referenced in MODULE.bazel files.
      # Handles file attributes and local_path_override.
      class ModulePathExtractor
        extend T::Sig

        EXTENSION_FILE_ATTRIBUTES = T.let(
          {
            "from_package" => %w(resolved swift registries).freeze,
            "from_cargo" => %w(cargo_lockfile lockfile manifests cargo_config).freeze,
            "from_specs" => %w(cargo_lockfile lockfile cargo_config).freeze
          }.freeze,
          T::Hash[String, T::Array[String]]
        )

        sig { params(module_file: DependencyFile, local_repo_names: T::Array[String]).void }
        def initialize(module_file:, local_repo_names: [])
          @module_file = module_file
          @local_repo_names = local_repo_names
        end

        sig { returns([T::Array[String], T::Array[String], T::Array[String]]) }
        def extract_paths
          content = T.must(@module_file.content)
          extension_file_paths, extension_package_paths = extract_extension_file_references(content)
          file_paths = extract_file_attribute_paths(content) + extension_file_paths
          directory_paths = extract_directory_paths(content)
          [file_paths.uniq, directory_paths.uniq, extension_package_paths.uniq]
        end

        private

        sig { returns(T::Array[String]) }
        attr_reader :local_repo_names

        # Extracts file paths from known MODULE.bazel file attributes.
        sig { params(content: String).returns(T::Array[String]) }
        def extract_file_attribute_paths(content)
          (
            extract_lock_file_paths(content) +
            extract_requirements_lock_paths(content) +
            extract_patches_paths(content) +
            extract_from_file_paths(content)
          ).compact
        end

        sig { params(content: String).returns(T::Array[String]) }
        def extract_lock_file_paths(content)
          content.scan(/lock_file\s*=\s*"([^"]+)"/).map { |match| PathConverter.label_to_path(T.must(match[0])) }
        end

        sig { params(content: String).returns(T::Array[String]) }
        def extract_requirements_lock_paths(content)
          content.scan(/requirements_lock\s*=\s*"([^"]+)"/).map do |match|
            PathConverter.label_to_path(T.must(match[0]))
          end
        end

        sig { params(content: String).returns(T::Array[String]) }
        def extract_patches_paths(content)
          patches = []
          content.scan(/patches\s*=\s*\[([^\]]+)\]/) do |match|
            match[0].scan(/"([^"]+)"/) { |file| patches << PathConverter.label_to_path(file[0]) }
          end
          content.scan(/patches\s*=\s*"([^"]+)"/) do |match|
            patches << PathConverter.label_to_path(match[0])
          end
          patches
        end

        sig { params(content: String).returns(T::Array[String]) }
        def extract_from_file_paths(content)
          content.scan(/from_file\s*=\s*"([^"]+)"/).map { |match| PathConverter.label_to_path(T.must(match[0])) }
        end

        sig { params(content: String).returns([T::Array[String], T::Array[String]]) }
        def extract_extension_file_references(content)
          file_paths = T.let([], T::Array[String])
          package_paths = T.let([], T::Array[String])

          FileParser::StarlarkParser.new(content, resolve_variables: true).parse_function_calls.each do |function_call|
            attributes = EXTENSION_FILE_ATTRIBUTES[function_call.name]
            next unless attributes

            attributes.each do |attribute|
              string_values(function_call.arguments[attribute]).each do |raw_label|
                # Extension labels use the module root, even inside included MODULE files.
                reference = PathConverter.local_label_to_paths(raw_label, local_repo_names: local_repo_names)
                next unless reference

                path, package_path = reference
                file_paths << path
                package_paths << package_path
              end
            end
          end

          [file_paths, package_paths]
        end

        sig { params(value: T.nilable(Object)).returns(T::Array[String]) }
        def string_values(value)
          case value
          when String
            [value]
          when Array
            value.flat_map { |item| string_values(item) }
          else
            []
          end
        end

        # Extracts directory paths from local_path_override attributes.
        sig { params(content: String).returns(T::Array[String]) }
        def extract_directory_paths(content)
          extract_local_path_override_paths(content)
            .reject { |path| PathConverter.should_filter_path?(path) }
            .map { |path| PathConverter.normalize_path(path) }
        end

        sig { params(content: String).returns(T::Array[String]) }
        def extract_local_path_override_paths(content)
          content.scan(/local_path_override\s*\([^)]*path\s*=\s*"([^"]+)"[^)]*\)/m).flatten
        end
      end
    end
  end
end
