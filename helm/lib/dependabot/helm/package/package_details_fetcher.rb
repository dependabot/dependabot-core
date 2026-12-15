# typed: strict
# frozen_string_literal: true

require "json"
require "date"
require "time"
require "excon"
require "sorbet-runtime"
require "dependabot/helm"
require "dependabot/helm/helpers"

module Dependabot
  module Helm
    module Package
      class PackageDetailsFetcher
        extend T::Sig

        # https://api.github.com/repos/prometheus-community/helm-charts/releases
        RELEASES_URL_GIT = "https://api.github.com/repos/"
        HELM_CHART_RELEASE = "/helm-charts/releases"
        HELM_CHART_INDEX_URL = "https://repo.broadcom.com/bitnami-files/index.yaml"

        sig do
          params(
            dependency: Dependency,
            credentials: T::Array[Dependabot::Credential]
          ).void
        end
        def initialize(dependency:, credentials:)
          @dependency = dependency
          @credentials = credentials
        end

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig { returns(Dependabot::Dependency) }
        attr_reader :dependency

        sig { params(repo_name: String).returns(T::Array[GitTagWithDetail]) }
        def fetch_tag_and_release_date_from_chart(repo_name)
          return [] if repo_name.empty?

          url = RELEASES_URL_GIT + repo_name + HELM_CHART_RELEASE
          Dependabot.logger.info("Fetching graph release details from URL: #{url}")

          begin
            response = Excon.get(url, headers: { "Accept" => "application/vnd.github.v3+json" })
          rescue Excon::Error => e
            Dependabot.logger.error("Failed to fetch releases from #{url}: #{e.message} ")
            return []
          end

          Dependabot.logger.error("Failed call details: #{response.body}") unless response.status == 200
          return [] if response.status != 200

          parse_github_response(response)
        end

        sig { params(response: Excon::Response).returns(T::Array[GitTagWithDetail]) }
        def parse_github_response(response)
          releases = JSON.parse(response.body)
          result_lines = releases.map do |release|
            GitTagWithDetail.new(
              tag: release["tag_name"],
              release_date: release["published_at"]
            )
          end
          result_lines.sort_by(&:tag).reverse
        rescue JSON::ParserError => e
          Dependabot.logger.error("Failed to parse JSON response: #{e.message} response body #{response.body}")
          []
        end

        sig { params(index_url: T.nilable(String), chart_name: String).returns(T::Array[GitTagWithDetail]) }
        def fetch_tag_and_release_date_helm_chart_index(index_url, chart_name)
          Dependabot.logger.info("Fetching fetch_tag_and_release_date_helm_chart_index:: #{index_url}")
          index_url = HELM_CHART_INDEX_URL if index_url.nil? || index_url.empty?
          result_lines = T.let([], T::Array[GitTagWithDetail])
          parsed_result = fetch_helm_chart_index(index_url)
          chart_entries = parsed_result&.fetch("entries", nil)
          chart_entries = chart_entries[chart_name] if chart_entries.is_a?(Hash)
          return result_lines unless chart_entries.is_a?(Array)

          chart_entries.each do |release|
            next unless release.is_a?(Hash)

            result_lines << GitTagWithDetail.new(
              tag: release["version"], # Extract the version field
              release_date: release["created"]&.to_s # Extract the created field
            )
          end
          result_lines
        end

        sig { params(repo_url: String).returns(String) }
        def build_index_url(repo_url)
          repo_url_trimmed = repo_url.strip.chomp("/")
          normalized_repo_url = repo_url_trimmed.gsub("oci://", "https://")
          "#{normalized_repo_url}/index.yaml"
        end

        sig do
          params(index_url: String, chart_name: String, version: String)
            .returns(T::Array[String])
        end
        def fetch_chart_source_urls_from_index(index_url, chart_name, version)
          chart = chart_index_entry(index_url, chart_name, version)
          return [] unless chart.is_a?(Hash)

          source_urls = T.let([], T::Array[String])
          urls = chart["urls"]
          if urls.is_a?(Array)
            urls.each do |url|
              source_urls << url if url.is_a?(String) && chart_release_download_url?(url)
            end
          end
          sources = chart["sources"]
          sources.each { |source| source_urls << source if source.is_a?(String) } if sources.is_a?(Array)
          home = chart["home"]
          source_urls << home if home.is_a?(String)
          source_urls
        end

        sig { params(url: String).returns(T::Boolean) }
        def chart_release_download_url?(url)
          url.match?(%r{\Ahttps://github\.com/[\w.-]+/[\w.-]+/releases/download/[^/?#]+/[^/?#]+\z})
        end

        sig do
          params(index_url: String, chart_name: String, version: String)
            .returns(T.nilable(T::Hash[String, Object]))
        end
        def chart_index_entry(index_url, chart_name, version)
          parsed_result = fetch_helm_chart_index(index_url)
          entries = parsed_result&.fetch("entries", nil)
          return unless entries.is_a?(Hash)

          chart_entries = entries[chart_name]
          return unless chart_entries.is_a?(Array)

          chart_entries.find do |entry|
            entry_version = entry["version"] if entry.is_a?(Hash)
            entry_version.is_a?(String) &&
              dependency.version_class.correct?(entry_version) &&
              entry_version.delete_prefix("v") == version.delete_prefix("v")
          end
        end

        sig { params(index_url: String).returns(T.nilable(T::Hash[String, Object])) }
        def fetch_helm_chart_index(index_url)
          Dependabot.logger.info("Fetching Helm chart index from #{index_url}")

          response = Excon.get(
            index_url,
            idempotent: true,
            middlewares: Excon.defaults[:middlewares] + [Excon::Middleware::RedirectFollower]
          )
          Dependabot.logger.info("Received response from #{index_url} with status #{response.status}")

          parsed_result = YAML.safe_load(response.body, permitted_classes: [Date, Time])
          return parsed_result if parsed_result.is_a?(Hash)

          Dependabot.logger.error("Error parsing Helm index: Expected a Hash")
          nil
        rescue Excon::Error => e
          Dependabot.logger.error("Error fetching Helm index from #{index_url}: #{e.message}")
          nil
        rescue StandardError => e
          Dependabot.logger.error("Error parsing Helm index: #{e.message}")
          nil
        end
      end
    end
  end
end
