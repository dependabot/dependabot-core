# typed: strong
# frozen_string_literal: true

# These all need to be required so the various classes can be registered in a
# lookup table of package manager names to concrete classes.

require "dependabot/docker"
require "uri"

require "dependabot/helm/file_fetcher"
require "dependabot/helm/file_parser"
require "dependabot/helm/file_updater"
require "dependabot/helm/update_checker"
require "dependabot/helm/package/package_details_fetcher"
require "dependabot/metadata_finders/base"

module Dependabot
  module Helm
    class MetadataFinder < Dependabot::Docker::MetadataFinder
      extend T::Sig

      private

      sig { override.returns(T.nilable(Dependabot::Source)) }
      def look_up_source
        chart_requirement = dependency.requirements.find do |requirement|
          requirement.metadata_symbol("type") == :helm_chart
        end
        return super unless chart_requirement

        chart_repository = chart_requirement.source_string("registry")
        return super unless chart_repository&.start_with?("https://")

        version = dependency.version
        return unless version

        package_details_fetcher = Package::PackageDetailsFetcher.new(
          dependency: dependency,
          credentials: credentials
        )
        index_url = package_details_fetcher.build_index_url(chart_repository)
        source_urls = package_details_fetcher.fetch_chart_source_urls_from_index(index_url, dependency.name, version)

        source_urls.each do |url|
          source = public_github_source(url)
          return source if source
        end

        nil
      end

      sig { params(url: String).returns(T.nilable(Dependabot::Source)) }
      def public_github_source(url)
        uri = URI.parse(url)
        return unless [uri.scheme, uri.host, uri.port] == ["https", "github.com", 443]

        path = T.must(uri.path)
        uri.path = "#{path}/" unless path.end_with?("/")
        source_url = "https://github.com#{uri.path}"
        return unless valid_github_source_path?(source_url)

        source = Dependabot::Source.from_url(source_url)
        return unless source
        return unless source.provider == "github" && source.hostname == "github.com"
        return unless public_repository?(source)

        source
      rescue URI::InvalidURIError => e
        Dependabot.logger.warn("Invalid Helm chart source URL: #{e.message}")
        nil
      end

      sig { params(source_url: String).returns(T::Boolean) }
      def valid_github_source_path?(source_url)
        source_match = source_url.match(Dependabot::Source::GITHUB_SOURCE)
        return false unless source_match

        source_match.begin(0) == 8 &&
          (source_match.end(0) == source_url.length || source_url[source_match.end(0)] == "/")
      end

      sig { params(candidate: Dependabot::Source).returns(T::Boolean) }
      def public_repository?(candidate)
        @repository_visibility ||= T.let({}, T.nilable(T::Hash[[String, String, String], T::Boolean]))
        key = [candidate.provider, candidate.hostname, candidate.repo]
        return T.must(@repository_visibility[key]) if @repository_visibility.key?(key)

        @repository_visibility[key] = super
      end

      sig { override.returns(T::Boolean) }
      def source_from_package_metadata?
        dependency.requirements.any? do |requirement|
          requirement.metadata_symbol("type") == :helm_chart &&
            requirement.source_string("registry")&.start_with?("https://")
        end
      end
    end
  end
end

Dependabot::Utils.register_requirement_class("helm", Dependabot::Docker::Requirement)
Dependabot::MetadataFinders.register("helm", Dependabot::Helm::MetadataFinder)

require "dependabot/helm/version"
Dependabot::Utils.register_version_class("helm", Dependabot::Helm::Version)

require "dependabot/pull_request_creator/labeler"
Dependabot::PullRequestCreator::Labeler
  .register_label_details("helm", name: "helm", colour: "E5F2FC")

require "dependabot/dependency"
Dependabot::Dependency.register_production_check("helm", ->(_) { true })
