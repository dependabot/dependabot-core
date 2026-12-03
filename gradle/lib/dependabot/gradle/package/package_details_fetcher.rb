# typed: strict
# frozen_string_literal: true

require "nokogiri"
require "dependabot/shared_helpers"
require "dependabot/update_checkers/version_filters"
require "dependabot/gradle/file_parser/repositories_finder"
require "dependabot/gradle/file_fetcher"
require "dependabot/gradle/update_checker"
require "dependabot/gradle/version"
require "dependabot/gradle/requirement"
require "dependabot/gradle/distributions"
require "dependabot/maven/utils/auth_headers_finder"
require "dependabot/maven/utils/url_helpers"
require "sorbet-runtime"
require "dependabot/logger"
require "dependabot/gradle/metadata_finder"
require "dependabot/gradle/package/release_date_extractor"
require "dependabot/gradle/package/version_release_date_fallback_fetcher"
require "dependabot/package/release_cooldown_options"

module Dependabot
  module Gradle
    module Package
      module EofRetry
        extend T::Sig

        EOF_RETRY_COUNT = 2

        sig do
          params(
            url: String,
            headers: T::Hash[T.any(String, Symbol), Object]
          ).returns(Excon::Response)
        end
        def self.get(url:, headers:)
          retries_remaining = EOF_RETRY_COUNT

          begin
            Dependabot::RegistryClient.get(url: url, headers: headers)
          rescue Excon::Error::Socket => e
            raise e unless e.socket_error.is_a?(EOFError) && retries_remaining.positive?

            retries_remaining -= 1
            retry
          end
        end
      end

      module RepositoryDetailsHelpers
        extend T::Sig

        sig do
          params(credentials: T::Array[Dependabot::Credential]).returns(T::Array[T::Hash[String, Object]])
        end
        def plugin_portal_repository_details(credentials)
          return [] if credentials.any? { |c| c["type"] == "maven_repository" && replaces_base?(c) }

          [{ "url" => Gradle::FileParser::RepositoriesFinder::GRADLE_PLUGINS_REPO, "auth_headers" => {} }]
        end

        sig { params(credential: T.any(Dependabot::Credential, T::Hash[String, Object])).returns(T::Boolean) }
        def replaces_base?(credential)
          return credential.replaces_base? if credential.is_a?(Dependabot::Credential)

          credential["replaces-base"] == true
        end

        sig do
          params(
            dependency: Dependabot::Dependency,
            dependency_files: T::Array[Dependabot::DependencyFile],
            credentials: T::Array[Dependabot::Credential],
            auth_headers_finder: Dependabot::Maven::Utils::AuthHeadersFinder
          ).returns(T::Array[T::Array[T::Hash[String, Object]]])
        end
        def plugin_repository_details_by_build(dependency:, dependency_files:, credentials:, auth_headers_finder:)
          requirement_files =
            (dependency.requirements.filter_map(&:file) +
              (dependency.subdependency_metadata || []).filter_map { |metadata| metadata[:file] })
            .filter_map { |name| dependency_files.find { |file| file.name == name } }.uniq

          if requirement_files.empty?
            return [
              plugin_repository_details(
                credentials: credentials,
                declared_repositories: [],
                dependency_repositories: []
              ) + credentials_repository_details(credentials: credentials, auth_headers_finder: auth_headers_finder)
            ]
          end

          grouped_details = T.let({}, T::Hash[String, T::Array[T::Hash[String, Object]]])
          requirement_files.each do |target_dependency_file|
            plugin_repository_settings_files(target_dependency_file, dependency_files).each do |settings_file|
              add_plugin_repository_details_for_build(
                grouped_details: grouped_details,
                target_dependency_file: target_dependency_file,
                settings_file: settings_file,
                dependency_files: dependency_files,
                credentials: credentials,
                auth_headers_finder: auth_headers_finder
              )
            end
          end
          grouped_details.values.map(&:uniq)
        end

        sig do
          params(
            grouped_details: T::Hash[String, T::Array[T::Hash[String, Object]]],
            target_dependency_file: Dependabot::DependencyFile,
            settings_file: T.nilable(Dependabot::DependencyFile),
            dependency_files: T::Array[Dependabot::DependencyFile],
            credentials: T::Array[Dependabot::Credential],
            auth_headers_finder: Dependabot::Maven::Utils::AuthHeadersFinder
          ).void
        end
        def add_plugin_repository_details_for_build(
          grouped_details:,
          target_dependency_file:,
          settings_file:,
          dependency_files:,
          credentials:,
          auth_headers_finder:
        )
          finder = Gradle::FileParser::RepositoriesFinder.new(
            dependency_files: dependency_files,
            target_dependency_file: target_dependency_file,
            credentials: credentials,
            settings_file: settings_file
          )
          declared_repositories = repository_details_for_urls(
            finder.plugin_management_repository_urls,
            auth_headers_finder
          )
          dependency_repositories = repository_details_for_urls(finder.repository_urls, auth_headers_finder)
          build_settings_file = settings_file || finder.build_settings_file
          build_key = build_settings_file&.name || File.dirname(target_dependency_file.name)
          repositories = plugin_repository_details(
            credentials: credentials,
            declared_repositories: declared_repositories,
            dependency_repositories: dependency_repositories
          ) + credentials_repository_details(credentials: credentials, auth_headers_finder: auth_headers_finder)
          (grouped_details[build_key] ||= []).concat(repositories)
        end

        sig do
          params(
            urls: T::Array[String],
            auth_headers_finder: Dependabot::Maven::Utils::AuthHeadersFinder
          ).returns(T::Array[T::Hash[String, Object]])
        end
        def repository_details_for_urls(urls, auth_headers_finder)
          urls.map { |url| { "url" => url, "auth_headers" => auth_headers_finder.auth_headers(url) } }
        end

        sig do
          params(
            target_dependency_file: Dependabot::DependencyFile,
            dependency_files: T::Array[Dependabot::DependencyFile]
          ).returns(T::Array[T.nilable(Dependabot::DependencyFile)])
        end
        def plugin_repository_settings_files(target_dependency_file, dependency_files)
          return [nil] unless target_dependency_file.name.end_with?(".toml")

          supported_settings = Gradle::FileParser::RepositoriesFinder::SUPPORTED_SETTINGS_FILE_NAMES
          importing_settings_files = dependency_files.select do |file|
            next false unless supported_settings.include?(File.basename(file.name))

            settings_file_imports_catalog?(file, target_dependency_file.name)
          end
          importing_settings_files.empty? ? [nil] : importing_settings_files.uniq
        end

        sig do
          params(settings_file: Dependabot::DependencyFile, catalog_path: String).returns(T::Boolean)
        end
        def settings_file_imports_catalog?(settings_file, catalog_path)
          parser = Gradle::FileFetcher::SettingsFileParser.new(settings_file: settings_file)
          settings_directory = File.dirname(settings_file.name)
          catalog_paths = parser.version_catalog_paths + ["gradle/libs.versions.toml"]

          catalog_paths.any? do |path|
            File.expand_path(path, settings_directory) == File.expand_path(catalog_path)
          end
        end

        sig do
          params(version_groups: T::Array[T::Array[T::Hash[Symbol, Object]]])
            .returns(T::Array[T::Hash[Symbol, Object]])
        end
        def common_version_details(version_groups)
          first_group = version_groups.first || []
          other_groups = version_groups.drop(1)
          first_group.select do |details|
            other_groups.all? do |group|
              group.any? { |other| other[:version].to_s == details[:version].to_s }
            end
          end
        end

        sig { returns(T.nilable(T::Array[T::Hash[Symbol, Object]])) }
        def distribution_version_details
          DistributionsFetcher.available_versions.map do |info|
            build_time = info[:build_time]
            release_date = begin
              Time.parse(build_time) if build_time.is_a?(String)
            rescue StandardError
              nil
            end

            {
              version: info[:version],
              released_at: release_date,
              source_url: Distributions::DISTRIBUTION_REPOSITORY_URL
            }
          end
        rescue StandardError
          nil
        end

        sig do
          params(
            credentials: T::Array[Dependabot::Credential],
            declared_repositories: T::Array[T::Hash[String, Object]],
            dependency_repositories: T::Array[T::Hash[String, Object]]
          ).returns(T::Array[T::Hash[String, Object]])
        end
        def plugin_repository_details(credentials:, declared_repositories:, dependency_repositories:)
          declared_plugin_portal = declared_repositories.any? do |repo|
            repo["url"] == Gradle::FileParser::RepositoriesFinder::GRADLE_PLUGINS_REPO
          end
          plugin_portal_repositories = []
          plugin_portal_repositories = plugin_portal_repository_details(credentials) unless declared_plugin_portal

          plugin_portal_repositories + declared_repositories + dependency_repositories
        end

        sig do
          params(
            credentials: T::Array[Dependabot::Credential],
            auth_headers_finder: Dependabot::Maven::Utils::AuthHeadersFinder
          ).returns(T::Array[T::Hash[String, String]])
        end
        def credentials_repository_details(credentials:, auth_headers_finder:)
          credentials
            .select { |cred| cred["type"] == "maven_repository" }
            .map do |cred|
            url = Maven::Utils::UrlHelpers.strip_trailing_slashes(cred.fetch("url"))
            { "url" => url, "auth_headers" => auth_headers_finder.auth_headers(url) }
          end
        end

        sig { returns(T::Array[T::Hash[String, Object]]) }
        def distribution_repository_details
          [{ "url" => Gradle::Distributions::DISTRIBUTION_REPOSITORY_URL, "auth_headers" => {} }]
        end

        sig { params(hash: T::Hash[String, Object], key: String).returns(String) }
        def string_key_value(hash, key)
          value = hash.fetch(key)
          return value if value.is_a?(String)

          Kernel.raise TypeError, "Expected #{key} to be a String"
        end

        sig { params(hash: T::Hash[String, Object]).returns(T::Hash[T.any(String, Symbol), Object]) }
        def auth_headers_value(hash)
          value = hash.fetch("auth_headers")
          return value if value.is_a?(Hash)

          Kernel.raise TypeError, "Expected auth_headers to be a Hash"
        end
      end

      module UnavailableRepositoryHelpers
        extend T::Sig

        # A rate limit or server error means the repository could not be read, not
        # that it has no versions. Raises for the central repo; for other repos the
        # URL is recorded so we can raise if no repository returned any versions.
        sig do
          params(response: Excon::Response, repository_url: String, credentials: T::Array[Dependabot::Credential]).void
        end
        def check_unavailable_response(response, repository_url, credentials)
          return unless response.status == 429 || response.status >= 500

          if base_repository_urls(credentials).include?(Maven::Utils::UrlHelpers.strip_trailing_slashes(repository_url))
            Kernel.raise RegistryError.new(
              response.status,
              "RegistryError: #{response.status} response status from #{repository_url}"
            )
          end

          unavailable_urls << repository_url unless unavailable_urls.include?(repository_url)
        end

        # Maven Central, or the registry that replaces it.
        sig { params(credentials: T::Array[Dependabot::Credential]).returns(T::Array[String]) }
        def base_repository_urls(credentials)
          central_url = Gradle::FileParser::RepositoriesFinder::CENTRAL_REPO_URL.gsub(%r{^.*://}, "")
          urls = %w(http:// https://).map { |protocol| protocol + central_url }
          credentials.each do |cred|
            next unless cred["type"] == "maven_repository" && cred.replaces_base? && cred["url"]

            urls << Maven::Utils::UrlHelpers.strip_trailing_slashes(T.must(cred["url"]))
          end
          urls
        end

        sig { params(versions_found: T::Boolean).void }
        def raise_if_repositories_unavailable(versions_found:)
          return if versions_found || unavailable_urls.empty?

          Kernel.raise PrivateSourceBadResponse, unavailable_urls.first
        end

        sig { returns(T::Array[String]) }
        def unavailable_urls
          @unavailable_urls ||= T.let([], T.nilable(T::Array[String]))
        end
      end

      class PackageDetailsFetcher
        extend T::Sig
        include RepositoryDetailsHelpers
        include UnavailableRepositoryHelpers

        CENTRAL_REPO_URL = "https://repo.maven.apache.org/maven2"
        KOTLIN_PLUGIN_REPO_PREFIX = "org.jetbrains.kotlin"
        TYPE_SUFFICES = %w(jre android java native_mt agp).freeze
        sig do
          params(
            dependency: Dependabot::Dependency,
            dependency_files: T::Array[Dependabot::DependencyFile],
            credentials: T::Array[Dependabot::Credential],
            forbidden_urls: T.nilable(T::Array[String]),
            cooldown_options: T.nilable(Dependabot::Package::ReleaseCooldownOptions)
          ).void
        end
        def initialize(dependency:, dependency_files:, credentials:, forbidden_urls:, cooldown_options: nil)
          @dependency = dependency
          @dependency_files = dependency_files
          @credentials = credentials
          @forbidden_urls = forbidden_urls
          @cooldown_options = cooldown_options
          @repositories = T.let(nil, T.nilable(T::Array[T::Hash[String, Object]]))
          @plugin_repository_groups = T.let(
            nil,
            T.nilable(T::Array[T::Array[T::Hash[String, Object]]])
          )
          @google_version_details = T.let(nil, T.nilable(Nokogiri::XML::Document))
          @dependency_repository_details = T.let(nil, T.nilable(T::Array[T::Hash[String, Object]]))
          @release_details = T.let(nil, T.nilable(T::Hash[String, T::Hash[Symbol, Object]]))
          @version_release_date_fallback_fetcher = T.let(nil, T.nilable(VersionReleaseDateFallbackFetcher))
        end

        sig { returns(Dependabot::Dependency) }
        attr_reader :dependency

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        attr_reader :dependency_files

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig { returns(T.nilable(T::Array[String])) }
        attr_reader :forbidden_urls

        # rubocop:disable Metrics/AbcSize, Metrics/PerceivedComplexity
        sig { returns(T::Array[T::Hash[Symbol, Object]]) }
        def fetch_available_versions
          package_releases = T.let([], T::Array[T::Hash[Symbol, Object]])
          version_groups = if plugin?
                             plugin_repository_groups.map { |group| version_details_for_repositories(group) }
                           else
                             [version_details_for_repositories(repositories)]
                           end
          version_details = plugin? ? common_version_details(version_groups) : version_groups.flatten

          version_details = version_details.sort_by { |details| Gradle::Version.new(details.fetch(:version).to_s) }
          release_date_info = @cooldown_options ? release_details : {}
          version_details.each do |info|
            package_releases << {
              version: Gradle::Version.new(info[:version].to_s),
              released_at: info[:released_at] || release_date_info[info[:version].to_s]&.fetch(:release_date),
              source_url: info[:source_url]
            }
          end
          if version_details.none? && T.must(forbidden_urls).any?
            raise PrivateSourceAuthenticationFailure, T.must(forbidden_urls).first
          end

          raise_if_repositories_unavailable(versions_found: version_details.any?)

          package_releases
        end
        # rubocop:enable Metrics/AbcSize,Metrics/PerceivedComplexity

        sig { params(release: Dependabot::Package::PackageRelease).returns(Dependabot::Package::PackageRelease) }
        def fetch_release_metadata(release:)
          return release if release.released_at

          release_date = release_details[release.version.to_s]&.fetch(:release_date, nil)
          release_date = nil unless release_date.is_a?(Time)
          hydrated_release = build_release_with_date(release, release_date)

          return hydrated_release if hydrated_release.released_at || !plugin?

          build_release_with_date(hydrated_release, version_release_date_fallback(release.version.to_s))
        end

        sig { returns(T::Hash[String, T::Hash[Symbol, Object]]) }
        def release_details
          @release_details ||= begin
            extractor = ReleaseDateExtractor.new(dependency_name: dependency.name, version_class: version_class)
            extractor.extract(
              repositories: repositories,
              dependency_metadata_fetcher: ->(repo) { dependency_metadata(repo) },
              release_info_metadata_fetcher: ->(repo) { release_info_metadata(repo) }
            )
          end
        end

        sig { params(version: String).returns(T.nilable(Time)) }
        def version_release_date_fallback(version)
          version_release_date_fallback_fetcher.fetch(version)
        end

        sig { params(repository_url: String, version: String).returns(String) }
        def plugin_version_pom_url(repository_url, version)
          group_id, artifact_id = group_and_artifact_ids
          group_id = "#{Dependabot::Gradle::MetadataFinder::KOTLIN_PLUGIN_REPO_PREFIX}.#{group_id}" if kotlin_plugin?
          pom_filename = "#{artifact_id}-#{version}.pom"
          File.join(repository_url, T.must(group_id).tr(".", "/"), artifact_id, version, pom_filename)
        end

        sig do
          params(
            release: Dependabot::Package::PackageRelease,
            release_date: T.nilable(Time)
          )
            .returns(Dependabot::Package::PackageRelease)
        end
        def build_release_with_date(release, release_date)
          Dependabot::Package::PackageRelease.new(
            version: release.version,
            released_at: release_date,
            latest: release.latest,
            yanked: release.yanked,
            yanked_reason: release.yanked_reason,
            downloads: release.downloads,
            url: release.url,
            package_type: release.package_type,
            language: release.language,
            tag: release.tag,
            details: release.details
          )
        end

        sig { returns(T::Array[T::Hash[String, Object]]) }
        def repositories
          return @repositories if @repositories

          details = if distribution?
                      distribution_repository_details
                    elsif plugin?
                      plugin_repository_groups.flatten.uniq
                    else
                      dependency_repository_details + credentials_repository_details(
                        credentials: credentials,
                        auth_headers_finder: auth_headers_finder
                      )
                    end

          @repositories =
            details.reject do |repo|
              next if repo["auth_headers"]

              details.any? { |r| r["url"] == repo["url"] && r["auth_headers"] != {} }
            end
        end

        sig { returns(T::Array[T::Array[T::Hash[String, Object]]]) }
        def plugin_repository_groups
          return @plugin_repository_groups if @plugin_repository_groups

          @plugin_repository_groups = plugin_repository_details_by_build(
            dependency: dependency,
            dependency_files: dependency_files,
            credentials: credentials,
            auth_headers_finder: auth_headers_finder
          )
        end

        sig { params(repository_details: T::Array[T::Hash[String, Object]]).returns(T::Array[T::Hash[Symbol, Object]]) }
        def version_details_for_repositories(repository_details)
          repository_details.map do |repo|
            url = repo.fetch("url")
            next distribution_version_details if url == Gradle::Distributions::DISTRIBUTION_REPOSITORY_URL
            next google_version_details if url == Gradle::FileParser::RepositoriesFinder::GOOGLE_MAVEN_REPO

            dependency_metadata(repo).css("versions > version")
                                     .select { |node| version_class.correct?(node.content) }
                                     .map { |node| version_class.new(node.content) }
                                     .map { |version| { version: version, source_url: url } }
          end.flatten.compact
        end

        sig { returns(T.nilable(T::Array[T::Hash[Symbol, Object]])) }
        def google_version_details
          url = Gradle::FileParser::RepositoriesFinder::GOOGLE_MAVEN_REPO
          group_id, artifact_id = group_and_artifact_ids

          dependency_metadata_url = "#{Gradle::FileParser::RepositoriesFinder::GOOGLE_MAVEN_REPO}/" \
                                    "#{T.must(group_id).tr('.', '/')}/" \
                                    "group-index.xml"

          @google_version_details ||=
            begin
              response = Dependabot::RegistryClient.get(url: dependency_metadata_url)
              Nokogiri::XML(response.body)
            end

          xpath = "/#{group_id}/#{artifact_id}"
          return unless @google_version_details.at_xpath(xpath)

          @google_version_details.at_xpath(xpath)
                                 .attributes.fetch("versions")
                                 .value.split(",")
                                 .select { |v| version_class.correct?(v) }
                                 .map { |v| version_class.new(v) }
                                 .map { |version| { version: version, source_url: url } }
        rescue Nokogiri::XML::XPath::SyntaxError
          nil
        end

        sig { params(repository_details: T::Hash[String, Object]).returns(Nokogiri::XML::Document) }
        def dependency_metadata(repository_details)
          @dependency_metadata ||= T.let({}, T.nilable(T::Hash[Integer, Nokogiri::XML::Document]))
          @dependency_metadata[repository_details.hash] ||=
            begin
              repository_url = string_key_value(repository_details, "url")
              response = EofRetry.get(
                url: dependency_metadata_url(repository_url),
                headers: auth_headers_value(repository_details)
              )

              check_response(response, repository_url)
              check_unavailable_response(response, repository_url, credentials)
              Nokogiri::XML(response.body)
            rescue URI::InvalidURIError
              Nokogiri::XML("")
            rescue Excon::Error::Socket, Excon::Error::Timeout,
                   Excon::Error::TooManyRedirects
              raise if central_repo_urls.include?(repository_details["url"])

              Nokogiri::XML("")
            end
        end

        sig { params(repository_details: T::Hash[String, Object]).returns(Nokogiri::HTML::Document) }
        def release_info_metadata(repository_details)
          @release_info_metadata ||= T.let({}, T.nilable(T::Hash[Integer, Nokogiri::HTML::Document]))
          @release_info_metadata[repository_details.hash] ||=
            begin
              repository_url = string_key_value(repository_details, "url")
              response = EofRetry.get(
                url: dependency_metadata_url(repository_url).gsub("maven-metadata.xml", ""),
                headers: auth_headers_value(repository_details)
              )

              check_response(response, repository_url)
              Nokogiri::HTML(response.body)
            rescue URI::InvalidURIError
              Nokogiri::HTML("")
            rescue Excon::Error::Socket, Excon::Error::Timeout,
                   Excon::Error::TooManyRedirects
              raise if central_repo_urls.include?(repository_details["url"])

              Nokogiri::HTML("")
            end
        end

        sig { returns(T::Array[T::Hash[String, Object]]) }
        def repository_urls
          plugin? ? repositories : dependency_repository_details
        end

        sig { params(response: Excon::Response, repository_url: String).void }
        def check_response(response, repository_url)
          return unless response.status == 401 || response.status == 403
          return if T.must(@forbidden_urls).include?(repository_url)
          return if central_repo_urls.include?(repository_url)

          T.must(@forbidden_urls) << repository_url
        end

        sig { returns(T::Array[T::Hash[String, Object]]) }
        def dependency_repository_details
          requirement_files =
            (dependency.requirements.filter_map(&:file) +
              (dependency.subdependency_metadata || []).filter_map { |metadata| metadata[:file] })
            .map { |name| dependency_files.find { |file| file.name == name } }

          @dependency_repository_details ||=
            requirement_files.flat_map do |target_file|
              Gradle::FileParser::RepositoriesFinder.new(
                dependency_files: dependency_files,
                target_dependency_file: target_file,
                credentials: credentials
              ).repository_urls
                                                    .map do |url|
                { "url" => url, "auth_headers" => auth_headers(url) }
              end
            end.uniq
        end

        sig { params(comparison_version: Object).returns(T::Boolean) }
        def matches_dependency_version_type?(comparison_version)
          return true unless dependency.version

          current_type = T.must(dependency.version)
                          .gsub("native-mt", "native_mt")
                          .split(/[.\-]/)
                          .find do |type|
            Dependabot::Gradle::UpdateChecker::VersionFinder::TYPE_SUFFICES.find { |s| type.include?(s) }
          end

          version_type = comparison_version.to_s
                                           .gsub("native-mt", "native_mt")
                                           .split(/[.\-]/)
                                           .find do |type|
            Dependabot::Gradle::UpdateChecker::VersionFinder::TYPE_SUFFICES.find { |s| type.include?(s) }
          end

          current_type == version_type
        end

        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def pom
          filename = T.must(dependency.requirements.first).file
          dependency_files.find { |f| f.name == filename }
        end

        sig { params(repository_url: String).returns(String) }
        def dependency_metadata_url(repository_url)
          group_id, artifact_id = group_and_artifact_ids
          group_id = "#{Dependabot::Gradle::MetadataFinder::KOTLIN_PLUGIN_REPO_PREFIX}.#{group_id}" if kotlin_plugin?

          "#{repository_url}/" \
            "#{T.must(group_id).tr('.', '/')}/" \
            "#{artifact_id}/" \
            "maven-metadata.xml"
        end

        sig { returns(T::Array[String]) }
        def group_and_artifact_ids
          if kotlin_plugin?
            [dependency.name,
             "#{Dependabot::Gradle::MetadataFinder::KOTLIN_PLUGIN_REPO_PREFIX}.#{dependency.name}.gradle.plugin"]
          elsif plugin?
            [dependency.name, "#{dependency.name}.gradle.plugin"]
          else
            dependency.name.split(":")
          end
        end

        sig { returns(T::Boolean) }
        def plugin?
          dependency.requirements.any? { |r| r.groups&.include?("plugins") }
        end

        sig { returns(T.nilable(T::Boolean)) }
        def kotlin_plugin?
          plugin? && dependency.requirements.any? { |r| r.groups&.include?("kotlin") }
        end

        sig { returns(T::Boolean) }
        def distribution?
          Distributions.distribution_requirements?(dependency.requirements)
        end

        sig { returns(VersionReleaseDateFallbackFetcher) }
        def version_release_date_fallback_fetcher
          @version_release_date_fallback_fetcher ||= VersionReleaseDateFallbackFetcher.new(
            dependency_name: dependency.name,
            repositories: repositories,
            forbidden_urls: T.must(forbidden_urls),
            pom_url_builder: ->(repository_url, version) { plugin_version_pom_url(repository_url, version) }
          )
        end

        sig { returns(T::Array[String]) }
        def central_repo_urls
          central_url_without_protocol =
            Gradle::FileParser::RepositoriesFinder::CENTRAL_REPO_URL
            .gsub(%r{^.*://}, "")

          %w(http:// https://).map { |p| p + central_url_without_protocol }
        end

        sig { returns(T.class_of(Dependabot::Version)) }
        def version_class
          dependency.version_class
        end

        sig { returns(Dependabot::Maven::Utils::AuthHeadersFinder) }
        def auth_headers_finder
          @auth_headers_finder ||= T.let(
            Dependabot::Maven::Utils::AuthHeadersFinder.new(credentials),
            T.nilable(Dependabot::Maven::Utils::AuthHeadersFinder)
          )
        end

        sig { params(maven_repo_url: String).returns(T::Hash[String, String]) }
        def auth_headers(maven_repo_url)
          auth_headers_finder.auth_headers(maven_repo_url)
        end
      end
    end
  end
end
