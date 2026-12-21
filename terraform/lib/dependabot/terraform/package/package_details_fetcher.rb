# typed: strong
# frozen_string_literal: true

require "json"
require "time"
require "excon"
require "sorbet-runtime"
require "dependabot/swift"
require "dependabot/error_report_context"
require "dependabot/git_tag_with_detail"
require "dependabot/registry_client"

module Dependabot
  module Terraform
    module Package
      class PackageDetailsFetcher
        extend T::Sig

        ObjectHash = T.type_alias { T::Hash[String, Object] }
        private_constant :ObjectHash

        RELEASE_URL_FOR_PROVIDER = "https://registry.terraform.io/v2/providers/"
        RELEASE_URL_FOR_MODULE = "https://registry.terraform.io/v2/modules/"
        APPLICATION_JSON = "JSON"
        INCLUDE_FOR_PROVIDER = "?include=provider-versions"
        INCLUDE_FOR_MODULE = "?include=module-versions"
        # https://registry.terraform.io/v2/providers/hashicorp/aws?include=provider-versions
        # https://registry.terraform.io/v2/modules/terraform-aws-modules/iam/aws?include=module-versions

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
        def fetch_tag_and_release_date_from_provider
          identifier = registry_identifier
          return [] if identifier.nil?

          url = RELEASE_URL_FOR_PROVIDER + identifier + INCLUDE_FOR_PROVIDER
          Dependabot.logger.info("Fetching provider release details from URL: #{url}")
          result_lines = T.let([], T::Array[GitTagWithDetail])
          # Fetch the releases from the provider API
          response = Dependabot::RegistryClient.get(url: url, headers: { "Accept" => "application/vnd.github.v3+json" })
          Dependabot.logger.error("Failed call details: #{response.body}") unless response.status == 200
          return result_lines unless response.status == 200

          result_lines = with_parse_error_context(response, url) do
            registry_release_tags(response.body, "provider-versions")
          end
          # Sort the result lines by tag in descending order
          result_lines.sort_by(&:tag).reverse
        end
        sig { returns(T::Array[GitTagWithDetail]) }
        def fetch_tag_and_release_date_from_module
          identifier = registry_identifier
          return [] if identifier.nil?

          url = RELEASE_URL_FOR_MODULE + identifier + INCLUDE_FOR_MODULE
          Dependabot.logger.info("Fetching provider release details from URL: #{url}")
          result_lines = T.let([], T::Array[GitTagWithDetail])
          # Fetch the releases from the provider API
          response = Dependabot::RegistryClient.get(url: url, headers: { "Accept" => "application/vnd.github.v3+json" })
          Dependabot.logger.error("Failed call details: #{response.body}") unless response.status == 200
          return result_lines unless response.status == 200

          result_lines = with_parse_error_context(response, url) do
            registry_release_tags(response.body, "module-versions")
          end
          # Sort the result lines by tag in descending order
          result_lines.sort_by(&:tag).reverse
        end

        sig do
          type_parameters(:R)
            .params(response: Excon::Response, url: String, blk: T.proc.returns(T.type_parameter(:R)))
            .returns(T.type_parameter(:R))
        end
        def with_parse_error_context(response, url, &blk)
          yield
        rescue JSON::ParserError => e
          ErrorReportContext.attach(
            e,
            { http_method: "GET", host: ErrorReportContext.host_for(url), http_status: response.status }
          )
          raise
        end

        sig { returns(T.nilable(Dependency::ObjectHash)) }
        def dependency_source_details
          return nil unless @dependency.source_details

          @dependency.source_details(allowed_types: ELIGIBLE_SOURCE_TYPES)
        end

        private

        sig { returns(T.nilable(String)) }
        def registry_identifier
          details = dependency_source_details
          return if details.nil?

          string_value(details.fetch(:module_identifier), "Terraform registry source module_identifier")
        end

        sig { params(body: String, release_type: String).returns(T::Array[GitTagWithDetail]) }
        def registry_release_tags(body, release_type)
          context = "Terraform registry #{release_type}"
          fields = object_hash(T.cast(JSON.parse(body), Object), context)
          included = fields.fetch("included", [])
          return [] if included == {}

          raise TypeError, "#{context} included must be an array" unless included.is_a?(Array)

          selected = T.let([], T::Array[[Integer, ObjectHash]])
          included.each_with_index do |entry, index|
            details = object_hash(T.cast(entry, Object), "#{context} included[#{index}]")
            selected << [index, details] if details["type"] == release_type
          end
          selected.map do |index, entry|
            location = "#{context} included[#{index}].attributes"
            attributes = object_hash(entry.fetch("attributes", {}), location)
            GitTagWithDetail.new(
              tag: string_value(attributes["version"], "#{location}.version"),
              release_date: optional_string_value(attributes["published-at"], "#{location}.published-at")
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
