# typed: strict
# frozen_string_literal: true

require "nokogiri"
require "sorbet-runtime"

module Dependabot
  module Maven
    class FileUpdater < Dependabot::FileUpdaters::Base
      class WrapperRepositoryConfigurer
        extend T::Sig

        sig { params(buildfile_name: String, repository_url: T.nilable(String)).void }
        def self.add(buildfile_name, repository_url)
          return unless repository_url

          raise "Could not find Maven build file #{buildfile_name}" unless File.file?(buildfile_name)

          document = Nokogiri::XML(File.read(buildfile_name)) { |config| config.strict.nonet }
          project = document.at_xpath("/*[local-name()='project']")
          raise "Could not add resolved registry: project element not found in #{buildfile_name}" unless project

          plugin_repositories = plugin_repositories_for(project, document)
          append_repository(plugin_repositories, document, repository_url)
          File.write(buildfile_name, document.to_xml)
        end

        sig do
          params(
            project: Nokogiri::XML::Node,
            document: Nokogiri::XML::Document
          ).returns(Nokogiri::XML::Node)
        end
        def self.plugin_repositories_for(project, document)
          plugin_repositories = project.at_xpath("./*[local-name()='pluginRepositories']")
          return plugin_repositories if plugin_repositories

          plugin_repositories = Nokogiri::XML::Node.new("pluginRepositories", document)
          repositories = project.at_xpath("./*[local-name()='repositories']")
          if repositories
            repositories.add_next_sibling(plugin_repositories)
          else
            following_element = project.at_xpath(
              "./*[local-name()='dependencies' or local-name()='dependencyManagement' or " \
              "local-name()='distributionManagement' or local-name()='reporting' or local-name()='properties']"
            )
            if following_element
              following_element.add_previous_sibling(plugin_repositories)
            else
              project.add_child(plugin_repositories)
            end
          end
          plugin_repositories
        end
        private_class_method :plugin_repositories_for

        sig do
          params(
            plugin_repositories: Nokogiri::XML::Node,
            document: Nokogiri::XML::Document,
            repository_url: String
          ).void
        end
        def self.append_repository(plugin_repositories, document, repository_url)
          existing_urls = plugin_repositories
                          .xpath("./*[local-name()='pluginRepository']/*[local-name()='url']")
                          .map(&:text)
          return if existing_urls.include?(repository_url)

          repository = Nokogiri::XML::Node.new("pluginRepository", document)
          id = Nokogiri::XML::Node.new("id", document)
          id.content = next_repository_id(plugin_repositories)
          url = Nokogiri::XML::Node.new("url", document)
          url.content = repository_url
          repository.add_child(id)
          repository.add_child(url)
          plugin_repositories.add_child(repository)
        end
        private_class_method :append_repository

        sig { params(plugin_repositories: Nokogiri::XML::Node).returns(String) }
        def self.next_repository_id(plugin_repositories)
          existing_ids = plugin_repositories
                         .xpath("./*[local-name()='pluginRepository']/*[local-name()='id']")
                         .map(&:text)
          repository_id = "dependabot-resolved-registry"
          suffix = 2
          while existing_ids.include?(repository_id)
            repository_id = "dependabot-resolved-registry-#{suffix}"
            suffix += 1
          end
          repository_id
        end
        private_class_method :next_repository_id
      end
    end
  end
end
