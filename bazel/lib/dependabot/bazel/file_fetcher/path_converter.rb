# typed: strict
# frozen_string_literal: true

require "dependabot/bazel/file_fetcher"
require "sorbet-runtime"

module Dependabot
  module Bazel
    class FileFetcher < Dependabot::FileFetchers::Base
      # Converts Bazel label syntax to filesystem paths
      class PathConverter
        extend T::Sig

        INVALID_PATH_COMPONENTS = %w(. ..).freeze

        sig { params(label: String, context_dir: T.nilable(String)).returns(String) }
        def self.label_to_path(label, context_dir: nil)
          path = strip_external_repo_prefix(label)
          return resolve_relative_path(path, context_dir) if relative_path?(path)

          convert_absolute_label_to_path(path)
        end

        # The package directory is distinct from the file's directory when a target contains slashes.
        sig do
          params(
            label: String,
            context_dir: String,
            local_repo_names: T::Array[String]
          ).returns(T.nilable([String, String]))
        end
        def self.local_label_to_paths(label, context_dir: "", local_repo_names: [])
          return if label.empty?

          label = normalize_local_repository_label(label, local_repo_names)
          return unless label

          package, target = label_package_and_target(label, context_dir)
          return if target.empty? || target == "."
          return unless (package.empty? || safe_relative_path?(package)) && safe_relative_path?(target)

          path = ["", "."].include?(package) ? target : "#{package}/#{target}"
          [path, package == "." ? "" : package]
        end

        sig { params(path: String).returns(T::Boolean) }
        def self.should_filter_path?(path)
          absolute_path_or_url?(path)
        end

        sig { params(path: String).returns(String) }
        def self.normalize_path(path)
          remove_leading_dot_slash(path)
        end

        sig { params(label: String).returns(String) }
        private_class_method def self.strip_external_repo_prefix(label)
          label.sub(%r{^@[^/]+//}, "")
        end

        sig { params(path: String).returns(T::Boolean) }
        private_class_method def self.safe_relative_path?(path)
          return false if path.start_with?("/", "\\") || path.match?(/\A[A-Za-z]:/)

          path_parts = path.split(%r{[/\\]}, -1)
          path_parts.none?(&:empty?) && !path_parts.intersect?(INVALID_PATH_COMPONENTS)
        end

        sig { params(label: String, local_repo_names: T::Array[String]).returns(T.nilable(String)) }
        private_class_method def self.normalize_local_repository_label(label, local_repo_names)
          return label.sub(%r{\A@{1,2}//}, "//") if label.start_with?("@//", "@@//")
          return label unless label.start_with?("@")

          repository = label.match(%r{\A@{1,2}([^/]+)//})
          return unless repository && local_repo_names.include?(T.must(repository[1]))

          label.sub(%r{\A@{1,2}[^/]+//}, "//")
        end

        sig { params(label: String, context_dir: String).returns([String, String]) }
        private_class_method def self.label_package_and_target(label, context_dir)
          if label.start_with?("//")
            package, separator, target = label.delete_prefix("//").partition(":")
            target = File.basename(package) if separator.empty?
            [package, target]
          else
            [context_dir, label.delete_prefix(":")]
          end
        end

        sig { params(path: String).returns(T::Boolean) }
        private_class_method def self.relative_path?(path)
          path.start_with?(":")
        end

        sig { params(path: String, context_dir: T.nilable(String)).returns(String) }
        private_class_method def self.resolve_relative_path(path, context_dir)
          relative_file = path.sub(/^:/, "")
          return relative_file if context_dir.nil? || context_dir == "."

          "#{context_dir}/#{relative_file}"
        end

        sig { params(path: String).returns(String) }
        private_class_method def self.convert_absolute_label_to_path(path)
          path_with_slashes = replace_colon_separator_with_slash(path)
          remove_leading_slashes(path_with_slashes)
        end

        sig { params(path: String).returns(String) }
        private_class_method def self.replace_colon_separator_with_slash(path)
          path.tr(":", "/")
        end

        sig { params(path: String).returns(String) }
        private_class_method def self.remove_leading_slashes(path)
          path.sub(%r{^/+}, "")
        end

        sig { params(path: String).returns(T::Boolean) }
        private_class_method def self.absolute_path_or_url?(path)
          path.start_with?("http://", "https://", "/", "@")
        end

        sig { params(path: String).returns(String) }
        private_class_method def self.remove_leading_dot_slash(path)
          path.sub(%r{^\./}, "")
        end
      end
    end
  end
end
