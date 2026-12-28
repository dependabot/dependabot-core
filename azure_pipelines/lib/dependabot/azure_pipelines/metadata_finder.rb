# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/logger"
require "dependabot/metadata_finders"
require "dependabot/metadata_finders/base"
require "dependabot/source"

require "dependabot/azure_pipelines/constants"
require "dependabot/azure_pipelines/package/azure_devops_organization"
require "dependabot/azure_pipelines/package/marketplace_client"
require "dependabot/azure_pipelines/package/package_details_fetcher"

module Dependabot
  module AzurePipelines
    class MetadataFinder < Dependabot::MetadataFinders::Base
      extend T::Sig

      # Restrict Marketplace links to supported repository roots without probing
      # untrusted hosts to discover their provider.
      REPOSITORY_URLS = T.let(
        {
          "github" => %r{\Ahttps?://github\.com/([\w.-]+/[\w.-]+)/?\z}i,
          "gitlab" => %r{\Ahttps?://gitlab\.com/([\w.-]+(?:/[\w.-]+)+)/?\z}i,
          "bitbucket" => %r{\Ahttps?://bitbucket\.org/([\w.-]+/[\w.-]+)/?\z}i,
          "azure" => %r{\Ahttps?://dev\.azure\.com/([\w.-]+(?:/[\w.-]+)?/_git/[\w.-]+)/?\z}i
        }.freeze,
        T::Hash[String, Regexp]
      )

      private

      sig { override.returns(T.nilable(Dependabot::Source)) }
      def look_up_source
        fetcher = Package::PackageDetailsFetcher.new(dependency: dependency, credentials: credentials)
        directory = fetcher.task_directory
        return extension_source(extension_repository_url(fetcher)) unless directory

        Dependabot::Source.new(
          provider: "github",
          repo: TASKS_REPO,
          directory: "#{TASKS_DIRECTORY}/#{directory}"
        )
      end

      sig { params(fetcher: Package::PackageDetailsFetcher).returns(T.nilable(String)) }
      def extension_repository_url(fetcher)
        organization = Package::AzureDevOpsOrganization.from_credentials(credentials)
        current = dependency.version
        return nil unless organization && current && Version.correct?(current)

        pin = Version.new(current)
        task = fetcher.task_definitions
                      .select { |definition| definition.version.truncate(pin.precision) == pin }
                      .max_by(&:version)
        extension_id = task&.extension_id
        contribution_version = task&.contribution_version
        return nil unless extension_id && contribution_version

        Package::MarketplaceClient.new(organization: organization).repository_url(extension_id, contribution_version)
      end

      sig { params(url: T.nilable(String)).returns(T.nilable(Dependabot::Source)) }
      def extension_source(url)
        return nil unless url

        REPOSITORY_URLS.each do |provider, pattern|
          repo = url[pattern, 1]&.delete_suffix(".git")
          next if !repo || repo.split("/", -1).any? { |part| part.empty? || part == "." || part == ".." }

          return Dependabot::Source.new(provider: provider, repo: repo)
        end

        Dependabot.logger.info("Ignoring an unsupported Marketplace repository URL for #{dependency.name}")
        nil
      end
    end
  end
end

Dependabot::MetadataFinders.register("azure_pipelines", Dependabot::AzurePipelines::MetadataFinder)
