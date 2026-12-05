# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/gradle/file_parser"
require "dependabot/maven/utils/url_helpers"

module Dependabot
  module Gradle
    class FileParser
      class RepositoriesFinder
        extend T::Sig

        SUPPORTED_BUILD_FILE_NAMES = %w(build.gradle build.gradle.kts).freeze
        SUPPORTED_SETTINGS_FILE_NAMES = %w(settings.gradle settings.gradle.kts).freeze

        # The Central Repo doesn't have special status for Gradle, but until
        # we're confident we're selecting repos correctly it's wise to include
        # it as a default.
        CENTRAL_REPO_URL = "https://repo.maven.apache.org/maven2"
        GOOGLE_MAVEN_REPO = "https://maven.google.com"
        GRADLE_PLUGINS_REPO = "https://plugins.gradle.org/m2"

        REPOSITORIES_BLOCK_START = /(?:^|\s)repositories\s*\{/

        GROOVY_MAVEN_REPO_REGEX = /maven\s*\{[^\}]*\surl[\s\(]=?[^'"]*['"](?<url>[^'"]+)['"]/

        KOTLIN_MAVEN_REPO_REGEX = /maven\((url\s?\=\s?)?(?:uri\(\s*)?["](?<url>[^"]+)["]\s*\)?\)/

        MAVEN_REPO_REGEX = /(#{KOTLIN_MAVEN_REPO_REGEX}|#{GROOVY_MAVEN_REPO_REGEX})/

        sig do
          params(
            dependency_files: T::Array[Dependabot::DependencyFile],
            target_dependency_file: T.nilable(Dependabot::DependencyFile),
            credentials: T::Array[Dependabot::Credential],
            settings_file: T.nilable(Dependabot::DependencyFile)
          ).void
        end
        def initialize(dependency_files:, target_dependency_file:, credentials: [], settings_file: nil)
          @dependency_files = dependency_files
          @credentials = credentials
          @settings_file = settings_file
          raise "No target file!" unless target_dependency_file

          @target_dependency_file = T.let(target_dependency_file, Dependabot::DependencyFile)
        end

        sig { returns(T::Array[String]) }
        def repository_urls
          repository_urls = T.let([], T::Array[String])
          repository_urls += inherited_repository_urls(top_level_buildfile)
          if top_level_buildfile
            FileParser.find_includes(T.must(top_level_buildfile), dependency_files).each do |dependency_file|
              repository_urls += inherited_repository_urls(dependency_file)
            end
          end
          repository_urls += own_buildfile_repository_urls
          repository_urls += own_buildfile_repository_urls(lockfile_buildfile) if lockfile?
          repository_urls += settings_file_repository_urls(top_level_settings_file)
          repository_urls = repository_urls.uniq

          return repository_urls unless repository_urls.empty?

          [central_repo_url]
        end

        sig { returns(T::Array[String]) }
        def plugin_management_repository_urls
          settings_file = top_level_settings_file
          return [] unless settings_file

          settings_file_content = comment_free_content(settings_file)
          plugin_management_blocks = T.let([], T::Array[String])

          settings_file_content.scan(/(?:^|\s)pluginManagement\s*\{/) do
            mtch = T.must(Regexp.last_match)
            plugin_management_blocks << T.must(mtch.post_match[0..closing_bracket_index(mtch.post_match)])
          end

          repository_urls_from(plugin_management_blocks.join("\n"))
        end

        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def build_settings_file
          top_level_settings_file
        end

        private

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        attr_reader :dependency_files

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig { returns(Dependabot::DependencyFile) }
        attr_reader :target_dependency_file

        sig { returns(T::Boolean) }
        def lockfile?
          File.basename(target_dependency_file.name) == "gradle.lockfile"
        end

        sig { params(dependency_file: T.nilable(Dependabot::DependencyFile)).returns(T::Array[String]) }
        def inherited_repository_urls(dependency_file)
          return [] unless dependency_file

          buildfile_content = comment_free_content(dependency_file)
          subproject_blocks = T.let([], T::Array[String])

          buildfile_content.scan(/(?:^|\s)allprojects\s*\{/) do
            mtch = T.must(Regexp.last_match)
            subproject_blocks <<
              T.must(mtch.post_match[0..closing_bracket_index(mtch.post_match)])
          end

          if top_level_buildfile != (lockfile? ? lockfile_buildfile : target_dependency_file)
            buildfile_content.scan(/(?:^|\s)subprojects\s*\{/) do
              mtch = T.must(Regexp.last_match)
              subproject_blocks <<
                T.must(mtch.post_match[0..closing_bracket_index(mtch.post_match)])
            end
          end

          repository_urls_from(subproject_blocks.join("\n"))
        end

        sig { params(buildfile: T.nilable(Dependabot::DependencyFile)).returns(T::Array[String]) }
        def own_buildfile_repository_urls(buildfile = top_level_buildfile)
          return [] unless buildfile

          buildfile_content = comment_free_content(buildfile)

          own_buildfile_urls = T.let([], T::Array[String])

          subproject_buildfile_content = buildfile_content.dup
          buildfile_content.scan(/(?:^|\s)subprojects\s*\{/) do
            mtch = T.must(Regexp.last_match)
            post_match = mtch.post_match
            section_to_remove = post_match[0..closing_bracket_index(post_match)]
            subproject_buildfile_content = subproject_buildfile_content.gsub(section_to_remove, "") if section_to_remove
          end

          own_buildfile_urls += repository_urls_from(buildfile_content)
          own_buildfile_urls += repository_urls_from(subproject_buildfile_content)
          own_buildfile_urls
        end

        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def lockfile_buildfile
          dependency_files.find do |file|
            SUPPORTED_BUILD_FILE_NAMES.include?(File.basename(file.name)) &&
              File.dirname(file.name) == File.dirname(target_dependency_file.name)
          end
        end

        sig { params(settings_file: T.nilable(Dependabot::DependencyFile)).returns(T::Array[String]) }
        def settings_file_repository_urls(settings_file)
          return [] unless settings_file

          settings_file_content = comment_free_content(settings_file)
          dependency_resolution_management_repositories = T.let([], T::Array[String])

          settings_file_content.scan(/(?:^|\s)dependencyResolutionManagement\s*\{/) do
            mtch = T.must(Regexp.last_match)
            dependency_resolution_management_repositories <<
              T.must(mtch.post_match[0..closing_bracket_index(mtch.post_match)])
          end

          repository_urls_from(dependency_resolution_management_repositories.join("\n"))
        end

        sig { params(buildfile_content: String).returns(T::Array[String]) }
        def repository_urls_from(buildfile_content) # rubocop:disable Metrics/AbcSize
          repository_urls = T.let([], T::Array[String])

          repository_blocks = T.let([], T::Array[String])
          buildfile_content.scan(REPOSITORIES_BLOCK_START) do
            mtch = T.must(Regexp.last_match)
            repository_blocks <<
              T.must(mtch.post_match[0..closing_bracket_index(mtch.post_match)])
          end

          repository_blocks.each do |block|
            repository_urls << GOOGLE_MAVEN_REPO if block.match?(/\sgoogle(?:\(|\s*\{)/)

            repository_urls << central_repo_url if block.match?(/\smavenCentral(?:\(|\s*\{)/)

            repository_urls << "https://jcenter.bintray.com/" if block.match?(/\sjcenter(?:\(|\s*\{)/)

            repository_urls << GRADLE_PLUGINS_REPO if block.match?(/\sgradlePluginPortal(?:\(|\s*\{)/)

            block.scan(MAVEN_REPO_REGEX) do
              repository_urls << T.must(T.must(Regexp.last_match).named_captures.fetch("url"))
            end
          end

          repository_urls
            .map { |url| url.strip.gsub(%r{/$}, "") }
            .select { |url| valid_url?(url) }
            .uniq
        end

        sig { returns(String) }
        def central_repo_url
          base_credential = credentials.find do |cred|
            cred["type"] == "maven_repository" && replaces_base?(cred) && cred["url"]
          end

          return CENTRAL_REPO_URL unless base_credential

          Maven::Utils::UrlHelpers.strip_trailing_slashes(T.must(base_credential["url"]))
        end

        sig { params(credential: T.any(Dependabot::Credential, T::Hash[String, Object])).returns(T::Boolean) }
        def replaces_base?(credential)
          if credential.is_a?(Dependabot::Credential)
            credential.replaces_base?
          else
            credential["replaces-base"] == true
          end
        end

        sig { params(string: String).returns(Integer) }
        def closing_bracket_index(string)
          closes_required = 1

          string.chars.each_with_index do |char, index|
            closes_required += 1 if char == "{"
            closes_required -= 1 if char == "}"
            return index if closes_required.zero?
          end

          0
        end

        sig { params(url: String).returns(T::Boolean) }
        def valid_url?(url)
          # Reject non-http URLs because they're probably parsing mistakes
          return false unless url.start_with?("http")

          URI.parse(url)
          true
        rescue URI::InvalidURIError
          false
        end

        sig { params(buildfile: Dependabot::DependencyFile).returns(String) }
        def comment_free_content(buildfile)
          T.must(buildfile.content)
           .gsub(%r{(?<=^|\s)//.*$}, "\n")
           .gsub(%r{(?<=^|\s)/\*.*?\*/}m, "")
        end

        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def top_level_buildfile
          build_directory =
            if top_level_settings_file
              File.dirname(T.must(top_level_settings_file).name)
            elsif lockfile?
              File.dirname(target_dependency_file.name)
            else
              "."
            end

          @top_level_buildfile = T.let(
            @top_level_buildfile || dependency_files.find do |f|
              SUPPORTED_BUILD_FILE_NAMES.include?(File.basename(f.name)) && File.dirname(f.name) == build_directory
            end,
            T.nilable(Dependabot::DependencyFile)
          )
        end

        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def top_level_settings_file
          @top_level_settings_file = T.let(
            @settings_file || @top_level_settings_file || containing_settings_file,
            T.nilable(Dependabot::DependencyFile)
          )
        end

        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def containing_settings_file
          settings_files = dependency_files.select do |file|
            next false unless SUPPORTED_SETTINGS_FILE_NAMES.include?(File.basename(file.name))

            directory = File.dirname(file.name)
            directory == "." || target_dependency_file.name.start_with?("#{directory}/")
          end
          settings_files.max_by { |file| File.dirname(file.name).length }
        end
      end
    end
  end
end
