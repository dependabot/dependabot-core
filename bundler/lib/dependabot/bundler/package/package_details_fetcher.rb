# typed: strict
# frozen_string_literal: true

require "json"
require "time"
require "excon"
require "nokogiri"
require "sorbet-runtime"
require "dependabot/registry_client"
require "dependabot/bundler"
require "dependabot/package/package_release"
require "dependabot/package/package_details"

module Dependabot
  module Bundler
    module Package
      class PackageDetailsFetcher
        extend T::Sig

        require_relative "../update_checker/shared_bundler_helpers"
        include Dependabot::Bundler::UpdateChecker::SharedBundlerHelpers

        RELEASES_URL = "%s/api/v1/versions/%s.json"
        COMPACT_INDEX_URL = "%s/info/%s"
        GEM_URL = "%s/gems/%s.gem"
        PACKAGE_TYPE = "gem"
        PACKAGE_LANGUAGE = "ruby"
        APPLICATION_JSON = "application/json"
        RUBYGEMS = "rubygems"
        GIT = "git"
        OTHER = "other"

        sig do
          params(
            dependency: Dependabot::Dependency,
            dependency_files: T::Array[Dependabot::DependencyFile],
            credentials: T::Array[Dependabot::Credential]
          ).void
        end
        def initialize(dependency:, dependency_files:, credentials:)
          @dependency = dependency
          @dependency_files = dependency_files
          @credentials = credentials
          @versions_api_registry = T.let(nil, T.nilable(String))

          @source_type = T.let(nil, T.nilable(String))
          @options = T.let({}, T::Hash[Symbol, T.untyped])
          @repo_contents_path = T.let(nil, T.nilable(String))
        end

        sig { returns(Dependabot::Dependency) }
        attr_reader :dependency

        sig { returns(T.nilable(String)) }
        attr_reader :versions_api_registry

        sig { override.returns(T::Array[T.untyped]) }
        attr_reader :dependency_files

        sig { override.returns(T::Array[T.untyped]) }
        attr_reader :credentials

        sig { override.returns(T::Hash[Symbol, T.untyped]) }
        attr_reader :options

        sig { override.returns(T.nilable(String)) }
        attr_reader :repo_contents_path

        sig { returns(T.nilable(Dependabot::Package::PackageDetails)) }
        def fetch
          case source_type
          when GIT, OTHER
            nil
          else
            rubygems_versions
          end
        end

        private

        # Example JSON Response Format:
        # eg https://rubygems.org/api/v1/versions/dependabot-common.json
        # response:
        # [
        # {
        #   authors: "Dependabot",
        #   built_at: "2025-03-20T00:00:00.000Z",
        #   created_at: "2025-03-20T14:48:33.295Z",
        #   description: "Dependabot-Common provides the shared code used across Dependabot. If you want support for
        #                 multiple package managers, you probably want the meta-gem dependabot-omnibus.",
        #   downloads_count: 382,
        #   metadata: {
        #   changelog_uri: "https://github.com/dependabot/dependabot-core/releases/tag/v0.302.0",
        #   bug_tracker_uri: "https://github.com/dependabot/dependabot-core/issues"
        #   },
        #   number: "0.302.0",
        #   summary: "Shared code used across Dependabot Core",
        #   platform: "ruby",
        #   rubygems_version: ">= 3.3.7",
        #   ruby_version: ">= 3.1.0",
        #   prerelease: false,
        #   licenses: [
        #   "MIT"
        #   ],
        #   requirements: [ ],
        #   sha: "e8ef286a91add81534c297425f2f2efc0c5671f3307307f7fad62c059ed8fca2",
        #   spec_sha: "cd0ac8f3462449bf19e7356dbc2ec83eec378b41702e03221ededc49875b1e1c"
        #   },
        #   {
        #   authors: "Dependabot",
        #   built_at: "2025-03-14T00:00:00.000Z",
        #   created_at: "2025-03-14T18:46:18.547Z",
        #   description: "Dependabot-Common provides the shared code used across Dependabot. If you want support for
        #                 multiple package managers, you probably want the meta-gem dependabot-omnibus.",
        #   downloads_count: 324,
        #   metadata: {
        #   changelog_uri: "https://github.com/dependabot/dependabot-core/releases/tag/v0.301.1",
        #   bug_tracker_uri: "https://github.com/dependabot/dependabot-core/issues"
        #   },
        #   number: "0.301.1",
        #   summary: "Shared code used across Dependabot Core",
        #   platform: "ruby",
        #   rubygems_version: ">= 3.3.7",
        #   ruby_version: ">= 3.1.0",
        #   prerelease: false,
        #   licenses: [
        #   "MIT"
        #   ],
        #   requirements: [ ],
        #   sha: "47e5948069571271d72c12f8c03106b415a00550857b6c5fb22aeb780cfe1da7",
        #   spec_sha: "7191388ac6fa0ea72ed7588f848b2b244a0dc5a4ec3e6b7c9d395296b0fa93d9"
        #   },
        # ...
        # ]
        sig { returns(Dependabot::Package::PackageDetails) }
        def rubygems_versions
          registry_url = get_url_from_dependency(dependency) || replaces_base_registry_url || "https://rubygems.org"

          fetch_and_process_rubygems_response(registry_url)
        end

        sig { params(registry_url: String).returns(Dependabot::Package::PackageDetails) }
        def fetch_and_process_rubygems_response(registry_url)
          response = registry_json_response_for_dependency(registry_url)

          unless response.status == 200
            error_msg = "Failed to fetch versions for '#{dependency.name}' from '#{registry_url}'. " \
                        "Status: #{response.status}"
            log_error(error_msg)
            return fetch_compact_index_response(registry_url)
          end

          return handle_empty_response(registry_url) if response.body.nil? || response.body.strip.empty?

          parse_rubygems_response(response, registry_url)
        end

        sig { params(registry_url: String).returns(Dependabot::Package::PackageDetails) }
        def fetch_compact_index_response(registry_url)
          response = Dependabot::RegistryClient.get(
            url: format(COMPACT_INDEX_URL, registry_url, dependency.name),
            headers: { "Accept" => "text/plain" }
          )
          return package_details([]) unless response.status == 200

          lines = response.body.to_s.lines(chomp: true).drop_while { |line| line != "---" }.drop(1)
          releases = lines.filter_map { |line| compact_index_release(line, registry_url) }
          package_details(releases)
        end

        sig do
          params(line: String, registry_url: String).returns(T.nilable(Dependabot::Package::PackageRelease))
        end
        def compact_index_release(line, registry_url)
          version_and_platform = line.split(" ", 2).first
          return nil unless version_and_platform && line.include?("|")

          version = T.must(version_and_platform.split("-", 2).first)
          return nil unless Dependabot::Bundler::Version.correct?(version)

          metadata = line.partition("|").last.split(",").to_h do |field|
            key, _, value = field.partition(":")
            [key, value]
          end

          package_release(
            version: version,
            released_at: compact_index_release_date(metadata["created_at"]),
            downloads: 0,
            url: format(GEM_URL, registry_url, "#{dependency.name}-#{version_and_platform}"),
            ruby_version: metadata["ruby"]&.tr("&", ",")
          )
        rescue Gem::Requirement::BadRequirementError
          nil
        end

        sig { params(created_at: T.nilable(String)).returns(T.nilable(Time)) }
        def compact_index_release_date(created_at)
          Time.iso8601(created_at) if created_at
        rescue ArgumentError
          nil
        end

        sig do
          params(response: Excon::Response, registry_url: String)
            .returns(Dependabot::Package::PackageDetails)
        end
        def parse_rubygems_response(response, registry_url)
          parsed_response = JSON.parse(response.body)

          unless parsed_response.is_a?(Array)
            log_error("Unexpected response format for '#{dependency.name}' from '#{registry_url}'")
            return package_details([])
          end

          package_releases = parsed_response.map do |release|
            gem_name_with_version = "#{dependency.name}-#{release['number']}"
            package_release(
              version: release["number"],
              released_at: Time.parse(release["created_at"]),
              downloads: release["downloads_count"] || 0,
              url: format(GEM_URL, registry_url, gem_name_with_version),
              ruby_version: release["ruby_version"]
            )
          end

          details = package_details(package_releases)
          @versions_api_registry = registry_url
          details
        rescue JSON::ParserError
          log_error("Failed to parse JSON response for '#{dependency.name}' from '#{registry_url}'")
          package_details([])
        rescue StandardError => e
          error_msg = "Unexpected error processing response for '#{dependency.name}' from " \
                      "'#{registry_url}': #{e.message}"
          log_error(error_msg)
          package_details([])
        end

        sig { params(registry_url: String).returns(Dependabot::Package::PackageDetails) }
        def handle_empty_response(registry_url)
          log_error("Empty response body for '#{dependency.name}' from '#{registry_url}'")
          package_details([])
        end

        sig { params(message: String).void }
        def log_error(message)
          Dependabot.logger.info(message)
        end

        sig { returns(T.nilable(String)) }
        def replaces_base_registry_url
          credential = credentials.find do |cred|
            cred["type"] == "rubygems_server" && cred.replaces_base?
          end
          return nil unless credential

          host = credential.fetch("host", nil)
          return nil unless host.is_a?(String) && !host.empty?

          url = "https://#{host}"
          url.end_with?("/") ? url.chop : url
        end

        sig { params(dependency: T.untyped).returns(T.nilable(String)) }
        def get_url_from_dependency(dependency)
          return nil unless dependency&.requirements&.any?

          first_requirement = dependency.requirements.first
          return nil unless first_requirement

          url = first_requirement.source_string("url")
          return nil unless url

          url.end_with?("/") ? url.chop : url
        end

        sig { params(registry_url: T.nilable(String)).returns(Excon::Response) }
        def registry_json_response_for_dependency(registry_url = "https://rubygems.org")
          url = format(RELEASES_URL, registry_url, dependency.name)

          Dependabot::RegistryClient.get(
            url: url,
            headers: { "Accept" => APPLICATION_JSON }
          )
        end

        sig { params(req_string: String).returns(Requirement) }
        def language_requirement(req_string)
          Requirement.new(req_string)
        end

        sig { returns(T.nilable(String)) }
        def source_type
          return nil unless dependency.requirements.any?

          first_requirement = dependency.requirements.first
          return nil unless first_requirement

          first_requirement.source_string("type")
        end

        sig { override.returns(String) }
        def bundler_version
          @bundler_version ||= T.let(Helpers.bundler_version(lockfile), T.nilable(String))
        end

        sig do
          params(releases: T::Array[Dependabot::Package::PackageRelease])
            .returns(Dependabot::Package::PackageDetails)
        end
        def package_details(releases)
          @package_details ||= T.let(
            Dependabot::Package::PackageDetails.new(
              dependency: dependency,
              releases: releases.reverse.uniq(&:version)
            ),
            T.nilable(Dependabot::Package::PackageDetails)
          )
        end

        sig do
          params(
            version: String,
            released_at: T.nilable(Time),
            downloads: Integer,
            url: String,
            ruby_version: T.nilable(String),
            yanked: T::Boolean
          ).returns(Dependabot::Package::PackageRelease)
        end
        def package_release(version:, released_at:, downloads:, url:, ruby_version:, yanked: false)
          Dependabot::Package::PackageRelease.new(
            version: Dependabot::Bundler::Version.new(version),
            released_at: released_at,
            yanked: yanked,
            yanked_reason: nil,
            downloads: downloads,
            url: url,
            package_type: PACKAGE_TYPE,
            language: Dependabot::Package::PackageLanguage.new(
              name: PACKAGE_LANGUAGE,
              version: nil,
              requirement: ruby_version ? language_requirement(ruby_version) : nil
            )
          )
        end
      end
    end
  end
end
