# typed: strict
# frozen_string_literal: true

require "json"
require "time"
require "excon"
require "sorbet-runtime"
require "dependabot/swift"

module Dependabot
  module Opentofu
    module Package
      class PackageDetailsFetcher
        extend T::Sig

        RELEASES_URL_GIT = "https://api.github.com/repos/"
        RELEASE_URL_FOR_PROVIDER = "https://api.opentofu.org/registry/docs/providers/"
        RELEASE_URL_FOR_MODULE = "https://api.opentofu.org/registry/docs/modules/"
        APPLICATION_JSON = "JSON"
        # https://api.opentofu.org/registry/docs/providers/hashicorp/aws/index.json
        # https://api.opentofu.org/registry/docs/modules/hashicorp/consul/aws/index.json

        ELIGIBLE_SOURCE_TYPES = %w(git provider registry).freeze

        sig do
          params(
            dependency: Dependency,
            credentials: T::Array[Dependabot::Credential],
            git_commit_checker: Dependabot::GitCommitChecker
          ).void
        end
        def initialize(dependency:, credentials:, git_commit_checker:)
          @dependency = dependency
          @credentials = credentials
          @git_commit_checker = git_commit_checker
        end

        sig { returns(Dependabot::GitCommitChecker) }
        attr_reader :git_commit_checker

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig { returns(T::Array[GitTagWithDetail]) }
        def fetch_tag_and_release_date
          truncate_github_url = @dependency.name.gsub("github.com/", "")
          url = RELEASES_URL_GIT + "#{truncate_github_url}/releases"
          result_lines = T.let([], T::Array[GitTagWithDetail])
          # Fetch the releases from the GitHub API
          response = Excon.get(
            url,
            headers: { "User-Agent" => "Dependabot (dependabot.com)",
                       "Accept" => "application/vnd.github.v3+json" }
          )
          Dependabot.logger.error("Failed call details: #{response.body}") unless response.status == 200
          return result_lines unless response.status == 200

          # Parse the JSON response
          releases = JSON.parse(response.body)

          # Extract version names and release dates into a hash
          releases.map do |release|
            result_lines << GitTagWithDetail.new(
              tag: release["tag_name"],
              release_date: release["published_at"]
            )
          end

          # sort the result lines by tag in descending order
          result_lines = result_lines.sort_by(&:tag).reverse
          # Log the extracted details for debugging
          Dependabot.logger.info("Extracted release details: #{result_lines}")
          result_lines
        end

        sig { returns(T::Array[GitTagWithDetail]) }
        def fetch_tag_and_release_date_from_provider
          identifier = registry_identifier
          return [] if identifier.nil?

          url = RELEASE_URL_FOR_PROVIDER + identifier + "/index.json"
          Dependabot.logger.info("Fetching provider release details from URL: #{url}")
          result_lines = T.let([], T::Array[GitTagWithDetail])
          # Fetch the releases from the provider API
          response = Excon.get(url, headers: { "Accept" => "application/vnd.github.v3+json" })
          Dependabot.logger.error("Failed call details: #{response.body}") unless response.status == 200
          return result_lines unless response.status == 200

          # Parse the JSON response
          releases = registry_versions(response.body)
          # Check if releases is an array and not empty
          return result_lines unless releases.is_a?(Array) && !releases.empty?

          result_lines = registry_release_tags(releases, "OpenTofu provider registry")
          # Sort the result lines by tag in descending order
          result_lines.sort_by(&:tag).reverse
        end
        sig { returns(T::Array[GitTagWithDetail]) }
        def fetch_tag_and_release_date_from_module
          identifier = registry_identifier
          return [] if identifier.nil?

          url = RELEASE_URL_FOR_MODULE + identifier + "/index.json"
          Dependabot.logger.info("Fetching provider release details from URL: #{url}")
          result_lines = T.let([], T::Array[GitTagWithDetail])
          # Fetch the releases from the provider API
          response = Excon.get(url, headers: { "Accept" => "application/vnd.github.v3+json" })
          Dependabot.logger.error("Failed call details: #{response.body}") unless response.status == 200
          return result_lines unless response.status == 200

          # Parse the JSON response
          releases = registry_versions(response.body)

          result_lines = registry_release_tags(releases, "OpenTofu module registry")
          # Sort the result lines by tag in descending order
          result_lines.sort_by(&:tag).reverse
        end

        sig { returns(T.nilable(Dependency::ObjectHash)) }
        def dependency_source_details
          return nil unless @dependency.source_details

          @dependency.source_details(allowed_types: ELIGIBLE_SOURCE_TYPES)
        end

        private

        ObjectHash = T.type_alias { T::Hash[String, Object] }
        private_constant :ObjectHash

        sig { returns(T.nilable(String)) }
        def registry_identifier
          details = dependency_source_details
          return if details.nil?

          string_value(details.fetch(:module_identifier), "OpenTofu registry source module_identifier")
        end

        sig { params(body: String).returns(Object) }
        def registry_versions(body)
          fields = object_hash(T.cast(JSON.parse(body), Object), "OpenTofu registry response")
          fields.fetch("versions", [])
        end

        sig { params(value: Object, context: String).returns(T::Array[GitTagWithDetail]) }
        def registry_release_tags(value, context)
          return [] if value == {}

          raise TypeError, "#{context} versions must be an array" unless value.is_a?(Array)

          value.each_with_index.map do |entry, index|
            location = "#{context} versions[#{index}]"
            fields = object_hash(T.cast(entry, Object), location)
            GitTagWithDetail.new(
              tag: string_value(fields["id"], "#{location}.id"),
              release_date: optional_string_value(fields["published"], "#{location}.published")
            )
          end
        end

        sig { params(value: Object, context: String).returns(ObjectHash) }
        def object_hash(value, context)
          raise TypeError, "#{context} must be an object" unless value.is_a?(Hash)

          value.to_h do |raw_key, raw_value|
            key = T.cast(raw_key, Object)
            raise TypeError, "#{context} keys must be strings" unless key.is_a?(String)

            [key, T.cast(raw_value, Object)]
          end
        end

        sig { params(value: Object, context: String).returns(String) }
        def string_value(value, context)
          return value if value.is_a?(String)

          raise TypeError, "#{context} must be a string"
        end

        sig { params(value: Object, context: String).returns(T.nilable(String)) }
        def optional_string_value(value, context)
          return if value.nil?

          string_value(value, context)
        end
      end
    end
  end
end
