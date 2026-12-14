# typed: strict
# frozen_string_literal: true

require "base64"
require "nokogiri"
require "sorbet-runtime"

require "dependabot/file_fetchers"
require "dependabot/file_fetchers/base"
require "dependabot/file_filtering"
require "dependabot/experiments"
require "dependabot/maven/file_parser/wrapper_mojo"
require "dependabot/maven/version"

module Dependabot
  module Maven
    # Config sanitization shares the fetcher's repository-boundary checks and support-file fetching.
    # rubocop:disable-next Metrics/ClassLength
    class FileFetcher < Dependabot::FileFetchers::Base
      extend T::Sig
      extend T::Helpers

      MODULE_SELECTOR = "project > modules > module, " \
                        "profile > modules > module"

      WRAPPER_PROPERTIES_RELATIVE = ".mvn/wrapper/maven-wrapper.properties"
      WRAPPER_JAR_RELATIVE        = ".mvn/wrapper/maven-wrapper.jar"
      WRAPPER_DOWNLOADER_RELATIVE = ".mvn/wrapper/MavenWrapperDownloader.java"
      MAVEN_CONFIG_RELATIVE       = ".mvn/maven.config"
      GLOBAL_SETTINGS_OPTIONS = %w(--global-settings -global-settings -gs).freeze
      UNMATERIALIZED_CONFIG_OPTIONS = %w(
        --toolchains
        -toolchains
        -t
        --global-toolchains
        -global-toolchains
        -gt
        --file
        -file
        -f
        --settings
        -settings
        -s
        --log-file
        -log-file
        -l
      ).freeze
      ATTACHED_FILE_OPTIONS = %w(
        --toolchains --global-toolchains --file --settings
        -toolchains -global-toolchains -file -settings
        -gt -t -f -s
      ).freeze
      CONFIG_OPTIONS_TO_STRIP = %w(
        -q --quiet -quiet
        -ntp --no-transfer-progress -no-transfer-progress
        -o --offline -offline
        -fn --fail-never
      ).freeze
      MAVEN_FAILURE_OPTIONS = %w(-fae -ff).freeze
      WRAPPER_UNIX_SCRIPTS    = %w(mvnw mvnwDebug).freeze
      WRAPPER_WINDOWS_SCRIPTS = %w(mvnw.cmd mvnwDebug.cmd).freeze
      WRAPPER_ALL_SCRIPTS     = T.let((WRAPPER_UNIX_SCRIPTS + WRAPPER_WINDOWS_SCRIPTS).freeze, T::Array[String])

      sig { override.params(filenames: T::Array[String]).returns(T::Boolean) }
      def self.required_files_in?(filenames)
        filenames.include?("pom.xml")
      end

      sig { override.returns(String) }
      def self.required_files_message
        "Repo must contain a pom.xml."
      end

      sig { override.returns(T::Array[DependencyFile]) }
      def fetch_files
        fetched_files = []
        fetched_files << pom
        poms = child_poms
        fetched_files += poms
        fetched_files += relative_path_parents(fetched_files)
        fetched_files += targetfiles
        fetched_files << extensions if extensions
        # Pass already-fetched poms so all_wrapper_files does not re-fetch them.
        fetched_files += all_wrapper_files([T.must(pom)] + poms)

        # Filter excluded files from final collection
        filtered_files = fetched_files.uniq.reject do |file|
          Dependabot::FileFiltering.should_exclude_path?(file.name, "file from final collection", @exclude_paths)
        end

        filtered_files
      end

      private

      sig { params(dir: String).returns(T::Array[DependencyFile]) }
      def wrapper_files_for_dir(dir)
        return [] unless Dependabot::Experiments.enabled?(:maven_wrapper_updater)

        # Strip leading "./" from root-level paths
        properties_path = File.join(dir, WRAPPER_PROPERTIES_RELATIVE).delete_prefix("./")
        properties = fetch_file_if_present(properties_path)
        return [] unless properties

        files = T.let([properties], T::Array[DependencyFile])
        files.concat(maven_config_files_for_dir(dir, T.must(properties.content)))
        WRAPPER_ALL_SCRIPTS.each do |script|
          script_path = dir == "." ? script : File.join(dir, script)
          f = fetch_file_if_present(script_path)
          f.mode = DependencyFile::Mode::EXECUTABLE if f && WRAPPER_UNIX_SCRIPTS.include?(script)
          files << f if f
        end

        content = T.must(properties.content)
        wrapper_url = FileParser::WrapperMojo.get_property_value(content, "wrapperUrl")
        dist_type = FileParser::WrapperMojo.resolve_distribution_type(content, wrapper_url)
        files + fetch_wrapper_artifact_files(dir, dist_type)
      rescue Dependabot::DependencyFileNotFound
        []
      end

      sig { params(dir: String, properties: String).returns(T::Array[DependencyFile]) }
      def maven_config_files_for_dir(dir, properties)
        config_path = File.join(dir, MAVEN_CONFIG_RELATIVE).delete_prefix("./")
        config = fetch_maven_support_file(config_path)
        return [] unless config

        settings_files = T.let([], T::Array[DependencyFile])
        config.content = sanitized_maven_config(dir, T.must(config.content), settings_files, properties)

        [config] + settings_files
      end

      sig do
        params(
          dir: String,
          content: String,
          settings_files: T::Array[DependencyFile],
          properties: String
        ).returns(String)
      end
      def sanitized_maven_config(dir, content, settings_files, properties)
        arguments = normalized_maven_config_arguments(content, properties)
        result = T.let([], T::Array[String])

        index = 0
        while index < arguments.length
          argument = arguments.fetch(index)

          if UNMATERIALIZED_CONFIG_OPTIONS.include?(argument)
            index = next_config_argument_index(arguments, index)
            next
          end

          if CONFIG_OPTIONS_TO_STRIP.include?(argument)
            index += 1
            next
          end

          if unmaterialized_config_option?(argument)
            index += 1
            next
          end

          if GLOBAL_SETTINGS_OPTIONS.include?(argument)
            index = append_separate_global_settings(dir, arguments, index, result, settings_files)
            next
          end

          settings_path = inline_global_settings_path(argument)
          if settings_path
            append_inline_global_settings(dir, settings_path, argument, result, settings_files)
            index += 1
            next
          end

          result << argument
          index += 1
        end

        sanitized = result.join("\n")
        content.end_with?("\n") ? "#{sanitized}\n" : sanitized
      end

      sig { params(content: String, properties: String).returns(T::Array[String]) }
      def normalized_maven_config_arguments(content, properties)
        lines = content.lines.map(&:strip).reject { |line| line.empty? || line.start_with?("#") }
        return lines unless legacy_maven_config?(properties)

        legacy_maven_config_arguments(lines)
      end

      sig { params(properties: String).returns(T::Boolean) }
      def legacy_maven_config?(properties)
        url = FileParser::WrapperMojo.get_property_value(properties, "distributionUrl")
        version = url && FileParser::WrapperMojo.extract_distribution_version(url)
        !!(version && Version.correct?(version) && Version.new(version) < Version.new("3.9"))
      end

      sig { params(lines: T::Array[String]).returns(T::Array[String]) }
      def legacy_maven_config_arguments(lines)
        expecting_value = T.let(false, T::Boolean)
        lines.flat_map do |line|
          tokens = maven_config_tokens(line)
          has_option_token = tokens.any? { |token| token.start_with?("-") }
          preserve_value_line = expecting_value && tokens.length > 1 && !has_option_token
          arguments = preserve_value_line ? [line] : tokens
          expecting_value = (GLOBAL_SETTINGS_OPTIONS + UNMATERIALIZED_CONFIG_OPTIONS).include?(arguments.last)
          arguments
        end
      end

      sig { params(line: String).returns(T::Array[String]) }
      def maven_config_tokens(line)
        tokens = T.let([], T::Array[String])
        token = +""
        quoted = T.let(false, T::Boolean)
        token_started = T.let(false, T::Boolean)

        line.each_char do |character|
          if character == '"'
            quoted = !quoted
            token_started = true
          elsif character.match?(/\s/) && !quoted
            if token_started
              tokens << token
              token = +""
              token_started = false
            end
          else
            token << character
            token_started = true
          end
        end
        tokens << token if token_started
        tokens
      end

      sig do
        params(
          dir: String,
          arguments: T::Array[String],
          index: Integer,
          result: T::Array[String],
          settings_files: T::Array[DependencyFile]
        ).returns(Integer)
      end
      def append_separate_global_settings(dir, arguments, index, result, settings_files)
        path = arguments[index + 1]
        settings_file = fetch_relative_support_file(dir, path) if path
        return next_config_argument_index(arguments, index) unless settings_file

        result << arguments.fetch(index)
        result << normalized_settings_path(dir, settings_file)
        settings_files << settings_file
        index + 2
      end

      sig { params(arguments: T::Array[String], index: Integer).returns(Integer) }
      def next_config_argument_index(arguments, index)
        path = arguments[index + 1]
        index + (path && !path.start_with?("-") ? 2 : 1)
      end

      sig do
        params(
          dir: String,
          settings_path: String,
          argument: String,
          result: T::Array[String],
          settings_files: T::Array[DependencyFile]
        ).void
      end
      def append_inline_global_settings(dir, settings_path, argument, result, settings_files)
        settings_file = fetch_relative_support_file(dir, settings_path)
        return unless settings_file

        normalized_path = normalized_settings_path(dir, settings_file)
        result << "#{argument.delete_suffix(settings_path)}#{normalized_path}"
        settings_files << settings_file
      end

      sig { params(dir: String, settings_file: DependencyFile).returns(String) }
      def normalized_settings_path(dir, settings_file)
        path = Pathname.new(settings_file.name).relative_path_from(Pathname.new(dir)).to_path
        path.start_with?("#", "-") ? "./#{path}" : path
      end

      sig { params(argument: String).returns(T::Boolean) }
      def unmaterialized_config_option?(argument)
        return true if argument.start_with?("--log-file=")

        UNMATERIALIZED_CONFIG_OPTIONS.any? { |option| argument.start_with?("#{option}=") } ||
          attached_short_file_option?(argument) ||
          (argument.start_with?("-l") && argument.delete_prefix("-l").include?("/"))
      end

      sig { params(argument: String).returns(T::Boolean) }
      def attached_short_file_option?(argument)
        return false if MAVEN_FAILURE_OPTIONS.include?(argument)
        return false if argument == "-threads" || argument.start_with?("-threads=")

        ATTACHED_FILE_OPTIONS.any? { |option| argument.start_with?(option) && argument != option }
      end

      sig { params(argument: String).returns(T.nilable(String)) }
      def inline_global_settings_path(argument)
        if argument.start_with?("--global-settings=")
          argument.delete_prefix("--global-settings=")
        elsif argument.start_with?("-global-settings=")
          argument.delete_prefix("-global-settings=")
        elsif argument.start_with?("-gs=")
          argument.delete_prefix("-gs=")
        elsif argument.start_with?("-gs")
          argument.delete_prefix("-gs")
        end
      end

      sig { params(dir: String, path: String).returns(T.nilable(DependencyFile)) }
      def fetch_relative_support_file(dir, path)
        return if path.start_with?("-") || Pathname.new(path).absolute?

        support_path = Pathname.new(File.join(dir, path)).cleanpath.to_path
        return if Dependabot::FileFiltering.should_exclude_path?(
          support_path,
          "Maven configuration support file",
          @exclude_paths
        )

        fetch_maven_support_file(support_path)
      end

      sig { params(path: String).returns(T.nilable(DependencyFile)) }
      def fetch_maven_support_file(path)
        return unless maven_support_file_within_repo?(path)

        fetch_support_file(path)
      end

      sig { params(path: String).returns(T::Boolean) }
      def maven_support_file_within_repo?(path)
        relative_directory = directory.delete_prefix("/")
        relative_directory = "." if relative_directory.empty?
        repository_relative_path = Pathname.new(
          File.join(relative_directory, path)
        ).cleanpath.to_path
        return false if repository_relative_path == ".." || repository_relative_path.start_with?("../")
        return true unless repo_contents_path

        repo_root = File.realpath(clone_repo_contents)
        repo_path = File.join(repo_root, repository_relative_path)
        real_path = File.realpath(repo_path)
        return false unless File.file?(real_path)

        real_path == repo_root || real_path.start_with?("#{repo_root}#{File::SEPARATOR}")
      rescue Errno::ENOENT
        true
      rescue Errno::ELOOP, Errno::ENOTDIR
        false
      end

      sig { params(dir: String, dist_type: String).returns(T::Array[DependencyFile]) }
      def fetch_wrapper_artifact_files(dir, dist_type)
        case dist_type
        when "bin", "script"
          jar_path = File.join(dir, WRAPPER_JAR_RELATIVE).delete_prefix("./")
          jar = fetch_file_if_present(jar_path)
          return [] unless jar

          jar.content = Base64.encode64(T.must(jar.content)) if jar.content
          jar.content_encoding = DependencyFile::ContentEncoding::BASE64
          [jar]
        when "source"
          dl_path = File.join(dir, WRAPPER_DOWNLOADER_RELATIVE).delete_prefix("./")
          downloader = fetch_file_if_present(dl_path)
          downloader ? [downloader] : []
        else
          []
        end
      end

      sig { params(poms: T::Array[DependencyFile]).returns(T::Array[DependencyFile]) }
      def all_wrapper_files(poms)
        seen_dirs = T.let(Set.new, T::Set[String])
        poms.filter_map do |pom_file|
          dir = File.dirname(pom_file.name)
          next if seen_dirs.include?(dir)

          seen_dirs << dir
          wrapper_files_for_dir(dir)
        end.flatten
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def pom
        @pom ||= T.let(fetch_file_from_host("pom.xml"), T.nilable(Dependabot::DependencyFile))
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def extensions
        @extensions ||= T.let(fetch_file_if_present(".mvn/extensions.xml"), T.nilable(Dependabot::DependencyFile))
      end

      sig { returns(T::Array[DependencyFile]) }
      def targetfiles
        repo_contents(raise_errors: false)
          .select { |f| f.type == "file" && f.name.end_with?(".target") }
          .map { |f| fetch_file_from_host(f.name) }
      rescue Dependabot::DirectoryNotFound, Octokit::NotFound
        []
      end

      sig { returns(T::Array[DependencyFile]) }
      def child_poms
        recursively_fetch_child_poms(T.must(pom), fetched_filenames: ["pom.xml"])
      end

      sig { params(fetched_files: T::Array[Dependabot::DependencyFile]).returns(T::Array[Dependabot::DependencyFile]) }
      def relative_path_parents(fetched_files)
        fetched_files.flat_map do |file|
          recursively_fetch_relative_path_parents(
            file,
            fetched_filenames: fetched_files.map(&:name)
          )
        end
      end

      sig do
        params(
          pom: Dependabot::DependencyFile,
          fetched_filenames: T::Array[String]
        ).returns(T::Array[Dependabot::DependencyFile])
      end
      def recursively_fetch_child_poms(pom, fetched_filenames:)
        base_path = File.dirname(pom.name)
        doc = Nokogiri::XML(pom.content)

        doc.css(MODULE_SELECTOR).flat_map do |module_node|
          relative_path = module_node.content.strip
          module_path = Pathname.new(File.join(base_path, relative_path)).cleanpath.to_path

          # Skip a module whose `pom.xml` was already collected via another path.
          next [] if fetched_filenames.include?(File.join(module_path, "pom.xml"))

          child_pom = fetch_child_pom(module_path)
          next [] if child_pom.nil?
          next [] if fetched_filenames.include?(child_pom.name)
          next [] if Dependabot::FileFiltering.should_exclude_path?(
            child_pom.name,
            "file from final collection",
            @exclude_paths
          )

          fetched_files = [
            child_pom,
            recursively_fetch_child_poms(
              child_pom,
              fetched_filenames: fetched_filenames + [child_pom.name]
            )
          ].flatten
          fetched_filenames += [child_pom.name] + fetched_files.map(&:name)
          fetched_files
        end
      end

      # Resolves a `<module>` value to its pom, preferring the module as a directory
      # (its `pom.xml`) and otherwise treating an `.xml` value as a pom file.
      sig { params(module_path: String).returns(T.nilable(Dependabot::DependencyFile)) }
      def fetch_child_pom(module_path)
        fetch_file_from_host(File.join(module_path, "pom.xml"))
      rescue Dependabot::DependencyFileNotFound
        # A non-`.xml` module may be a git submodule, which we can't update.
        unless module_path.end_with?(".xml")
          fetch_file_from_host(File.join(module_path, "pom.xml"), fetch_submodules: true)
          return nil
        end

        # An `.xml` value may be a custom-named pom file rather than a directory.
        begin
          fetch_file_from_host(module_path)
        rescue Dependabot::DependencyFileNotFound
          fetch_file_from_host(module_path, fetch_submodules: true)
          nil
        rescue Errno::EISDIR
          # An `.xml` directory with no `pom.xml` inside it; re-raise so the
          # error carries the full source-directory path.
          fetch_file_from_host(File.join(module_path, "pom.xml"))
        end
      end

      sig do
        params(
          pom: Dependabot::DependencyFile,
          fetched_filenames: T::Array[String]
        ).returns(T::Array[Dependabot::DependencyFile])
      end
      def recursively_fetch_relative_path_parents(pom, fetched_filenames:)
        path = parent_path_for_pom(pom)

        return [] if path.nil? || fetched_filenames.include?(path)

        full_path_parts =
          [directory.gsub(%r{^/}, ""), path].reject(&:empty?).compact

        full_path = Pathname.new(File.join(full_path_parts)).cleanpath.to_path

        return [] if full_path.start_with?("..")

        parent_pom = fetch_file_from_host(path)

        return [] unless fetched_pom_is_parent(pom, parent_pom)

        [
          parent_pom,
          recursively_fetch_relative_path_parents(
            parent_pom,
            fetched_filenames: fetched_filenames + [parent_pom.name]
          )
        ].flatten
      rescue Dependabot::DependencyFileNotFound
        []
      end

      sig { params(pom: Dependabot::DependencyFile).returns(T.nilable(String)) }
      def parent_path_for_pom(pom)
        doc = Nokogiri::XML(pom.content)
        doc.remove_namespaces!

        return unless doc.at_xpath("/project/parent")

        relative_parent_path =
          doc.at_xpath("/project/parent/relativePath")&.content&.strip || ".."

        name_parts = [
          File.dirname(pom.name),
          relative_parent_path,
          relative_parent_path.end_with?(".xml") ? nil : "pom.xml"
        ].compact.reject(&:empty?)

        Pathname.new(File.join(name_parts)).cleanpath.to_path
      end

      sig { params(pom: Dependabot::DependencyFile, parent_pom: Dependabot::DependencyFile).returns(T::Boolean) }
      def fetched_pom_is_parent(pom, parent_pom)
        pom_doc = Nokogiri::XML(pom.content).remove_namespaces!
        pom_artifact_id, pom_group_id, pom_version = fetch_pom_unique_ids(pom_doc, true)

        parent_doc = Nokogiri::XML(parent_pom.content).remove_namespaces!
        parent_artifact_id, parent_group_id, parent_version = fetch_pom_unique_ids(parent_doc, false)

        if parent_group_id.nil?
          [parent_artifact_id, parent_version] == [pom_artifact_id, pom_version]
        else
          [parent_group_id, parent_artifact_id, parent_version] == [pom_group_id, pom_artifact_id, pom_version]
        end
      end

      sig { params(doc: Nokogiri::XML::Document, check_parent_node: T::Boolean).returns(T::Array[T.nilable(String)]) }
      def fetch_pom_unique_ids(doc, check_parent_node)
        parent = check_parent_node ? "/parent" : ""
        group_id = doc.at_xpath("/project#{parent}/groupId")&.content&.strip
        artifact_id = doc.at_xpath("/project#{parent}/artifactId")&.content&.strip
        version = doc.at_xpath("/project#{parent}/version")&.content&.strip
        [artifact_id, group_id, version]
      end
    end
  end
end

Dependabot::FileFetchers.register("maven", Dependabot::Maven::FileFetcher)
