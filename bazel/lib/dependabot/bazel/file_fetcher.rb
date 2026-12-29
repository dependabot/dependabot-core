# typed: strong
# frozen_string_literal: true

require "dependabot/file_fetchers"
require "dependabot/file_fetchers/base"
require "dependabot/bazel/version"

module Dependabot
  module Bazel
    class FileFetcher < Dependabot::FileFetchers::Base
      extend T::Sig

      require_relative "file_fetcher/path_converter"
      require_relative "file_fetcher/bzl_file_fetcher"
      require_relative "file_fetcher/module_path_extractor"
      require_relative "file_fetcher/directory_tree_fetcher"
      require_relative "file_fetcher/downloader_config_fetcher"
      require_relative "file_fetcher/include_extractor"

      WORKSPACE_FILES = %w(WORKSPACE WORKSPACE.bazel).freeze
      MODULE_FILE = "MODULE.bazel"
      CONFIG_FILES = %w(.bazelrc MODULE.bazel.lock .bazelversion maven_install.json BUILD BUILD.bazel).freeze

      sig { override.returns(String) }
      def self.required_files_message
        "Repo must contain a WORKSPACE, WORKSPACE.bazel, or MODULE.bazel file."
      end

      sig { override.params(filenames: T::Array[String]).returns(T::Boolean) }
      def self.required_files_in?(filenames)
        filenames.any? { |name| WORKSPACE_FILES.include?(name) || name.end_with?(MODULE_FILE) }
      end

      sig { override.returns(T::Array[DependencyFile]) }
      def fetch_files
        fetched_files = T.let([], T::Array[DependencyFile])
        fetched_files += workspace_files
        fetched_files += module_files
        fetched_files += config_files
        fetched_files += referenced_files_from_modules
        fetched_files += downloader_config_files

        return fetched_files.uniq(&:name) if fetched_files.any?

        raise Dependabot::DependencyFileNotFound.new(nil, self.class.required_files_message)
      end

      sig { override.returns(T.nilable(T::Hash[Symbol, T.anything])) }
      def ecosystem_versions
        bazelversion_file = fetch_file_if_present(".bazelversion")
        bazel_version = Dependabot::Bazel::Version.version_from_file(bazelversion_file) || "unknown"

        { package_managers: { "bazel" => bazel_version } }
      end

      private

      sig { returns(T::Array[DependencyFile]) }
      def workspace_files
        files = T.let([], T::Array[DependencyFile])

        WORKSPACE_FILES.each do |filename|
          file = fetch_file_if_present(filename)
          files << file if file
        end

        files
      end

      sig { returns(T::Array[DependencyFile]) }
      def module_files
        files = T.let([], T::Array[DependencyFile])

        module_file_items.each do |item|
          file = fetch_file_if_present(item.name)
          files << file if file
        end

        files
      end

      sig { returns(T::Array[Dependabot::FileFetchers::RepositoryContent]) }
      def module_file_items
        repo_contents(raise_errors: false).select { |f| f.type == "file" && f.name.end_with?(MODULE_FILE) }
      end

      sig { returns(T::Array[DependencyFile]) }
      def config_files
        files = T.let([], T::Array[DependencyFile])

        CONFIG_FILES.map do |filename|
          file = if filename == ".bazelversion"
                   fetch_bazelversion_file
                 else
                   fetch_file_if_present(filename)
                 end
          files << file if file
        end

        files
      end

      sig { returns(T.nilable(DependencyFile)) }
      def fetch_bazelversion_file
        file = fetch_file_if_present(".bazelversion")
        return file if file
        return if [".", "/"].include?(directory)

        fetch_file_from_parent_directories(".bazelversion")
      end

      sig { params(filename: String).returns(T.nilable(DependencyFile)) }
      def fetch_file_from_parent_directories(filename)
        (1..directory.split("/").count).each do |i|
          candidate_path = ("../" * i) + filename
          file = fetch_file_if_present(candidate_path)
          if file
            file.name = filename
            return file
          end
        end
        nil
      end

      # Fetches files referenced in MODULE.bazel and their associated BUILD files.
      # Bazel requires BUILD files to recognize directories as valid packages.
      # Also fetches files included via include() statements.
      sig { returns(T::Array[DependencyFile]) }
      def referenced_files_from_modules
        files = T.let([], T::Array[DependencyFile])
        directories_with_files = T.let(Set.new, T::Set[String])
        local_override_directories = T.let(Set.new, T::Set[String])

        included_module_files = fetch_included_module_files(directories_with_files)
        files += included_module_files
        all_module_files = module_files + included_module_files
        local_repo_names = root_module_repo_names(all_module_files)
        traversal_state = BzlFileFetcher::TraversalState.new

        all_module_files.each do |module_file|
          module_refs = fetch_module_referenced_files(
            module_file,
            directories_with_files,
            local_repo_names,
            traversal_state
          )
          files += T.cast(module_refs[:files], T::Array[DependencyFile])
          T.cast(module_refs[:local_override_dirs], T::Array[String]).each { |dir| local_override_directories.add(dir) }
        end

        files += fetch_build_files_with_loads(directories_with_files, local_repo_names, traversal_state)
        files += fetch_local_override_directory_trees(local_override_directories)

        files
      end

      # Fetches files referenced by a single MODULE.bazel file.
      sig do
        params(
          module_file: DependencyFile,
          directories_with_files: T::Set[String],
          local_repo_names: T::Array[String],
          traversal_state: BzlFileFetcher::TraversalState
        ).returns(T::Hash[Symbol, T.anything])
      end
      def fetch_module_referenced_files(module_file, directories_with_files, local_repo_names, traversal_state)
        files = T.let([], T::Array[DependencyFile])
        local_override_dirs = T.let([], T::Array[String])

        extractor = ModulePathExtractor.new(module_file: module_file, local_repo_names: local_repo_names)
        file_paths, directory_paths, package_paths = extractor.extract_paths

        bzl_fetcher = BzlFileFetcher.new(
          source_file: module_file,
          fetcher: self,
          local_repo_names: local_repo_names,
          traversal_state: traversal_state
        )
        bzl_files = bzl_fetcher.fetch_bzl_files

        directories_with_files.merge(bzl_fetcher.package_directories)

        files += bzl_files
        package_paths.each { |path| directories_with_files.add(path) }
        files += fetch_paths_and_track_directories(file_paths, directories_with_files)

        directory_paths.each { |dir| local_override_dirs << dir unless dir == "." }

        { files: files, local_override_dirs: local_override_dirs }
      end

      sig do
        params(
          directories: T::Set[String],
          local_repo_names: T::Array[String],
          traversal_state: BzlFileFetcher::TraversalState
        ).returns(T::Array[DependencyFile])
      end
      def fetch_build_files_with_loads(directories, local_repo_names, traversal_state)
        files = T.let([], T::Array[DependencyFile])
        pending = directories.dup
        visited = T.let(Set.new, T::Set[String])
        tree_fetcher = DirectoryTreeFetcher.new(fetcher: self)

        until pending.empty?
          visited.merge(pending)
          build_files = tree_fetcher.fetch_build_files_for_directories(pending)
          pending = Set.new

          build_files.each do |build_file|
            files << build_file
            bzl_fetcher = BzlFileFetcher.new(
              source_file: build_file,
              fetcher: self,
              local_repo_names: local_repo_names,
              traversal_state: traversal_state
            )
            files.concat(bzl_fetcher.fetch_bzl_files)
            pending.merge(bzl_fetcher.package_directories - visited)
          end
        end

        files.uniq(&:name)
      end

      sig { params(module_files: T::Array[DependencyFile]).returns(T::Array[String]) }
      def root_module_repo_names(module_files)
        root_module = module_files.find { |file| file.name == MODULE_FILE }
        return [] unless root_module

        parser = FileParser::StarlarkParser.new(T.must(root_module.content), resolve_variables: true)
        module_call = parser.parse_function_calls.find { |function_call| function_call.name == "module" }
        return [] unless module_call

        repo_name = module_call.arguments["repo_name"]
        repo_name = module_call.arguments["name"] unless repo_name.is_a?(String)
        repo_name.is_a?(String) && !repo_name.empty? ? [repo_name] : []
      end

      # Fetches all files included via include() statements from module files.
      sig { params(directories: T::Set[String]).returns(T::Array[DependencyFile]) }
      def fetch_included_module_files(directories)
        included_files = T.let([], T::Array[DependencyFile])
        visited = T.let(Set.new, T::Set[String])

        module_files.each do |module_file|
          visited.add(module_file.name)
          include_extractor = IncludeExtractor.new(module_file: module_file, fetcher: self)
          new_files, include_dirs = include_extractor.fetch_included_files

          new_files.each do |file|
            unless visited.include?(file.name)
              included_files << file
              visited.add(file.name)
            end
          end

          include_dirs.each { |dir| directories.add(dir) }
        end

        included_files
      end

      # Fetches files and tracks their directories for BUILD file resolution.
      # Directories are tracked even if the referenced file doesn't exist yet,
      # as Bazel requires BUILD files to recognize directories as valid packages.
      sig do
        params(
          paths: T::Array[String],
          directories: T::Set[String]
        ).returns(T::Array[DependencyFile])
      end
      def fetch_paths_and_track_directories(paths, directories)
        files = T.let([], T::Array[DependencyFile])
        paths.each do |path|
          next if repo_contents_path && File.directory?(File.join(clone_repo_contents, directory, path))

          # Track the directory regardless of whether the file exists
          dir = File.dirname(path)
          directories.add(dir) unless dir == "."

          fetched_file = fetch_file_if_present(path)
          files << fetched_file if fetched_file
        end
        files
      end

      # Fetches complete directory trees for local module overrides.
      sig { params(directories: T::Set[String]).returns(T::Array[DependencyFile]) }
      def fetch_local_override_directory_trees(directories)
        tree_fetcher = DirectoryTreeFetcher.new(fetcher: self)
        files = T.let([], T::Array[DependencyFile])
        directories.each { |dir| files += tree_fetcher.fetch_directory_tree(dir) }
        files
      end

      sig { returns(T::Array[DependencyFile]) }
      def downloader_config_files
        config_fetcher = DownloaderConfigFetcher.new(fetcher: self)
        config_fetcher.fetch_downloader_config_files
      end
    end
  end
end

Dependabot::FileFetchers.register("bazel", Dependabot::Bazel::FileFetcher)
