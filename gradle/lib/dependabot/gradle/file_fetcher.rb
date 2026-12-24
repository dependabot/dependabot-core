# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/file_fetchers"
require "dependabot/file_fetchers/base"
require "dependabot/file_filtering"

module Dependabot
  module Gradle
    class FileFetcher < Dependabot::FileFetchers::Base
      extend T::Sig
      extend T::Helpers

      require_relative "file_parser"
      require_relative "file_fetcher/settings_file_parser"

      SUPPORTED_LOCK_FILE_NAMES = %w(gradle.lockfile).freeze

      SUPPORTED_BUILD_FILE_NAMES =
        %w(build.gradle build.gradle.kts).freeze

      SUPPORTED_SETTINGS_FILE_NAMES =
        %w(settings.gradle settings.gradle.kts).freeze

      SUPPORTED_WRAPPER_FILES_PATH = %w(
        gradlew
        gradlew.bat
        gradle/wrapper/gradle-wrapper.jar
        gradle/wrapper/gradle-wrapper.properties
      ).freeze

      PLUGIN_SOURCE_SET_DIRS =
        %w(src/main/java src/main/kotlin src/main/groovy src/main/resources).freeze

      sig do
        override
          .params(
            source: Dependabot::Source,
            credentials: T::Array[Dependabot::Credential],
            repo_contents_path: T.nilable(String),
            options: T::Hash[Symbol, Object],
            update_config: T.nilable(Dependabot::Config::UpdateConfig)
          )
          .void
      end
      def initialize(source:, credentials:, repo_contents_path: nil, options: {}, update_config: nil)
        super

        @lockfile_name = T.let(SUPPORTED_LOCK_FILE_NAMES.first, String)
        @buildfile_name = T.let(nil, T.nilable(String))
      end

      sig { override.params(filenames: T::Array[String]).returns(T::Boolean) }
      def self.required_files_in?(filenames)
        filenames.any? do |filename|
          SUPPORTED_BUILD_FILE_NAMES.any? { |supported| filename.end_with?(supported) }
        end
      end

      sig { override.returns(String) }
      def self.required_files_message
        "Repo must contain a build.gradle / build.gradle.kts file."
      end

      sig { override.returns(T::Array[DependencyFile]) }
      def fetch_files
        fetched_files = all_buildfiles_in_build(".").uniq

        # Filter excluded files from final collection
        filtered_files = fetched_files.reject do |file|
          Dependabot::FileFiltering.should_exclude_path?(file.name, "file from final collection", @exclude_paths)
        end

        filtered_files
      end

      private

      # Builds can include themselves or each other (e.g. `includeBuild(".")` or a child build
      # that includes its parent with `includeBuild("..")`), so each build is only visited once.
      # The returned array may have duplicates.
      sig { params(root_dir: String, visited: T::Set[String]).returns(T::Array[DependencyFile]) }
      def all_buildfiles_in_build(root_dir, visited = Set.new)
        return [] unless visited.add?(root_dir)

        files = [buildfile(root_dir), settings_file(root_dir), *version_catalog_files(root_dir), lockfile(root_dir),
                 properties_file(root_dir)]
                .compact
        visited_scripts = Set.new
        files += dependency_script_plugins(root_dir, root_dir, files, visited_scripts)
        files += wrapper_files(root_dir)
        files += subproject_buildfiles(root_dir, visited_scripts)
        files += subproject_lockfiles(root_dir)
        files += convention_plugin_source_files(files, root_dir)

        files + included_builds(root_dir)
                .flat_map { |dir| all_buildfiles_in_build(dir, visited) }
      end

      # Only fetch source trees for *nested* project directories (e.g. "build-logic/convention"
      # or "included/convention"), plus the root of a non-top-level build (e.g. "build-logic" or
      # "buildSrc" itself), never the top-level repo root ("app" style modules of the outermost
      # build). This targets the common convention-plugin module pattern - whether declared at an
      # included/buildSrc build's own root or nested within it - without recursively scanning
      # every ordinary top-level application module of the outermost build.
      sig { params(files: T::Array[DependencyFile], root_dir: String).returns(T::Array[DependencyFile]) }
      def convention_plugin_source_files(files, root_dir)
        nested_plugin_project_dirs(files, root_dir).flat_map do |project_dir|
          PLUGIN_SOURCE_SET_DIRS.flat_map do |relative_dir|
            fetch_tree_support_files(clean_join([project_dir, relative_dir]))
          end
        end
      end

      sig { params(files: T::Array[DependencyFile], root_dir: String).returns(T::Array[String]) }
      def nested_plugin_project_dirs(files, root_dir)
        buildfile_dirs(files).select { |dir| plugin_source_eligible_dir?(dir, root_dir) }
      end

      # A directory is eligible for convention-plugin source scanning if it's nested below the
      # outermost repo root (contains a "/"), or if it's the own root of a build that is itself
      # nested (i.e. root_dir isn't the outermost "."), such as an included build or buildSrc.
      sig { params(dir: String, root_dir: String).returns(T::Boolean) }
      def plugin_source_eligible_dir?(dir, root_dir)
        return true if root_dir != "." && dir == root_dir

        dir.include?("/")
      end

      sig { params(files: T::Array[DependencyFile]).returns(T::Array[String]) }
      def buildfile_dirs(files)
        files.filter_map do |file|
          next unless SUPPORTED_BUILD_FILE_NAMES.include?(File.basename(file.name))

          clean_join([File.dirname(file.name)])
        end
      end

      sig { params(dir: String).returns(T::Array[DependencyFile]) }
      def fetch_tree_support_files(dir)
        entries = repo_contents(dir: dir, raise_errors: false)
        return [] if entries.empty?

        entries.flat_map do |entry|
          entry_path = clean_join([dir, entry.name])
          if entry.type == "dir"
            fetch_tree_support_files(entry_path)
          else
            file = fetch_support_file(entry_path)
            file ? [file] : []
          end
        end
      rescue Dependabot::DependencyFileNotFound
        []
      end

      sig { params(root_dir: String).returns(T::Array[String]) }
      def included_builds(root_dir)
        builds = []

        # buildSrc is implicit: included but not declared in settings.gradle
        buildsrc = repo_contents(dir: root_dir, raise_errors: false)
                   .find { |item| item.type == "dir" && item.name == "buildSrc" }
        builds << clean_join([root_dir, "buildSrc"]) if buildsrc

        return builds unless settings_file(root_dir)

        builds += SettingsFileParser
                  .new(settings_file: T.must(settings_file(root_dir)))
                  .included_build_paths
                  .map { |p| clean_join([root_dir, p]) }

        builds.uniq
      end

      sig { params(parts: T::Array[String]).returns(String) }
      def clean_join(parts)
        Pathname.new(File.join(parts)).cleanpath.to_path
      end

      sig { params(root_dir: String).returns(T::Array[DependencyFile]) }
      def subproject_lockfiles(root_dir)
        return [] unless settings_file(root_dir)

        subproject_paths =
          SettingsFileParser
          .new(settings_file: T.must(settings_file(root_dir)))
          .subproject_paths

        subproject_paths.filter_map do |path|
          lockfile_path = File.join(root_dir, path, @lockfile_name)

          # Skip excluded subproject lockfiles
          next nil if Dependabot::FileFiltering.should_exclude_path?(
            lockfile_path,
            "subproject lockfile in subproject '#{path}'",
            @exclude_paths
          )

          fetch_file_from_host(lockfile_path)
        rescue Dependabot::DependencyFileNotFound
          # Gradle itself doesn't worry about missing subprojects, so we don't
          nil
        end
      end

      sig { params(root_dir: String, visited_scripts: T::Set[String]).returns(T::Array[DependencyFile]) }
      def subproject_buildfiles(root_dir, visited_scripts)
        return [] unless settings_file(root_dir)

        subproject_paths =
          SettingsFileParser
          .new(settings_file: T.must(settings_file(root_dir)))
          .subproject_paths

        subproject_paths.filter_map do |path|
          subproject_dir = File.join(root_dir, path)

          file =
            if @buildfile_name
              buildfile_path = File.join(subproject_dir, @buildfile_name)

              # Skip excluded subproject buildfiles
              next nil if Dependabot::FileFiltering.should_exclude_path?(
                buildfile_path,
                "subproject buildfile in subproject '#{path}'",
                @exclude_paths
              )

              fetch_file_from_host(buildfile_path)
            else
              # Skip excluded subproject directories
              next nil if Dependabot::FileFiltering.should_exclude_path?(
                subproject_dir,
                "subproject directory for subproject '#{path}'",
                @exclude_paths
              )

              buildfile(subproject_dir)
            end

          files = [file].compact
          files + dependency_script_plugins(root_dir, subproject_dir, files, visited_scripts)
        rescue Dependabot::DependencyFileNotFound
          # Gradle itself doesn't worry about missing subprojects, so we don't
          nil
        end.flatten
      end

      sig { params(dir: String).returns(T::Array[DependencyFile]) }
      def wrapper_files(dir)
        SUPPORTED_WRAPPER_FILES_PATH.filter_map do |filename|
          file = fetch_file_if_present(File.join(dir, filename))
          next unless file

          if File.basename(file.name) == "gradle-wrapper.jar"
            file.content = Base64.encode64(T.must(file.content)) if file.content
            file.content_encoding = DependencyFile::ContentEncoding::BASE64
          end

          file.mode = DependencyFile::Mode::EXECUTABLE if File.basename(file.name) == "gradlew"
          file
        rescue Dependabot::DependencyFileNotFound
          # Gradle itself doesn't worry about missing subprojects, so we don't
          nil
        end
      end

      sig { params(root_dir: String).returns(T::Array[DependencyFile]) }
      def version_catalog_files(root_dir)
        # We only look for version catalogs in the root project, not in included builds.
        return [] unless root_dir == "."

        paths = [clean_join([root_dir, "gradle", "libs.versions.toml"])]

        if (settings = settings_file(root_dir))
          parser = SettingsFileParser.new(settings_file: settings)
          paths += parser.version_catalog_paths.filter_map { |p| catalog_path_in_repo(root_dir, p) }
        end

        paths.uniq.filter_map { |p| fetch_file_if_present(p) }
      end

      sig { params(root_dir: String, path: String).returns(T.nilable(String)) }
      def catalog_path_in_repo(root_dir, path)
        joined = clean_join([root_dir, path])
        return joined unless path.start_with?("/") || clean_join([".", directory, joined]).start_with?("../")

        Dependabot.logger.warn("Ignoring version catalog path outside the repository: #{path}")
        nil
      end

      sig do
        params(
          file: T.nilable(Dependabot::DependencyFile),
          root_dir: String,
          project_dir: String
        ).returns(T::Array[String])
      end
      def parse_include_names(file, root_dir, project_dir)
        FileParser
          .find_include_names(file)
          .reject { |path| path.include?("://") }
          .map do |path|
            resolved_path =
              if path.include?("$rootDir")
                path.gsub("$rootDir", root_dir)
              elsif path.include?("$projectDir")
                path.gsub("$projectDir", project_dir)
              else
                Pathname.new(project_dir).join(path).to_s
              end

            Pathname.new(resolved_path).cleanpath.to_s
          end
      end

      sig { params(path: String).returns(T.nilable(Dependabot::DependencyFile)) }
      def fetch_dependency(path)
        # Skip excluded dependency script plugins
        return if Dependabot::FileFiltering.should_exclude_path?(
          path,
          "dependency script plugin",
          @exclude_paths
        )

        fetch_file_from_host(path)
      rescue Dependabot::DependencyFileNotFound
        return if file_exists_in_submodule?(path)
        return if path.include?("${")

        raise
      end

      sig do
        params(
          root_dir: String,
          project_dir: String,
          files: T::Array[DependencyFile],
          visited: T::Set[String]
        ).returns(T::Array[DependencyFile])
      end
      def dependency_script_plugins(root_dir, project_dir, files, visited)
        dependency_plugin_files =
          files.select { |file| file.name.end_with?(".gradle", ".gradle.kts") }
               .flat_map { |file| parse_include_names(file, root_dir, project_dir) }
               .uniq
               .reject { |path| visited.include?(path) }
               .reject { |path| path == ".." || path.start_with?("../") }
               .filter_map do |path|
                 visited.add(path)
                 fetch_dependency(path)
               end

        return dependency_plugin_files if dependency_plugin_files.empty?

        dependency_plugin_files + dependency_script_plugins(root_dir, project_dir, dependency_plugin_files, visited)
      end

      sig { params(path: T.any(Pathname, String)).returns(T::Boolean) }
      def file_exists_in_submodule?(path)
        fetch_file_from_host(path, fetch_submodules: true)
        true
      rescue Dependabot::DependencyFileNotFound
        false
      end

      sig { params(dir: String).returns(T.nilable(DependencyFile)) }
      def lockfile(dir)
        fetch_file_if_present(File.join(dir, @lockfile_name))
      end

      sig { params(dir: String).returns(T.nilable(DependencyFile)) }
      def properties_file(dir)
        fetch_file_if_present(File.join(dir, "gradle.properties"))
      end

      sig { params(dir: String).returns(T.nilable(DependencyFile)) }
      def buildfile(dir)
        file = find_first(dir, SUPPORTED_BUILD_FILE_NAMES) || return
        @buildfile_name ||= File.basename(file.name)
        file
      end

      sig { params(dir: String).returns(T.nilable(DependencyFile)) }
      def settings_file(dir)
        find_first(dir, SUPPORTED_SETTINGS_FILE_NAMES)
      end

      sig { params(dir: String, supported_names: T::Array[String]).returns(T.nilable(DependencyFile)) }
      def find_first(dir, supported_names)
        paths = supported_names
                .map { |name| clean_join([dir, name]) }
                .each do |path|
          return cached_files[path] || next
        end
        fetch_first_if_present(paths)
      end

      sig { returns(T::Hash[String, DependencyFile]) }
      def cached_files
        @cached_files ||= T.let({}, T.nilable(T::Hash[String, DependencyFile]))
      end

      sig { params(paths: T::Array[String]).returns(T.nilable(DependencyFile)) }
      def fetch_first_if_present(paths)
        paths.each do |path|
          file = fetch_file_if_present(path) || next
          cached_files[path] = file
          return file
        end
        nil
      end
    end
  end
end

Dependabot::FileFetchers.register("gradle", Dependabot::Gradle::FileFetcher)
