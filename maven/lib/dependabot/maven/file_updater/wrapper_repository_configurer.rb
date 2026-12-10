# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/maven/file_updater"
require "nokogiri"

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

          repository_id = next_repository_id(document)
          repositories = repository_section_for(project, document, "repositories")
          append_repository(repositories, document, "repository", repository_url, repository_id)
          plugin_repositories = repository_section_for(project, document, "pluginRepositories")
          append_repository(plugin_repositories, document, "pluginRepository", repository_url, repository_id)
          File.write(buildfile_name, document.to_xml)
        end

        sig do
          params(
            project: Nokogiri::XML::Node,
            document: Nokogiri::XML::Document,
            section_name: String
          ).returns(Nokogiri::XML::Node)
        end
        def self.repository_section_for(project, document, section_name)
          section = project.at_xpath("./*[local-name()='#{section_name}']")
          return section if section

          section = Nokogiri::XML::Node.new(section_name, document)
          previous_names, following_names = section_order(section_name)
          insert_section(project, section, previous_names, following_names)
          section
        end
        private_class_method :repository_section_for

        sig { params(section_name: String).returns([T::Array[String], T::Array[String]]) }
        def self.section_order(section_name)
          previous_names = %w(dependencyManagement dependencies)
          following_names = %w(build reporting profiles)
          if section_name == "repositories"
            [previous_names, %w(pluginRepositories build reporting profiles)]
          else
            [previous_names + ["repositories"], following_names]
          end
        end
        private_class_method :section_order

        sig do
          params(
            project: Nokogiri::XML::Node,
            section: Nokogiri::XML::Node,
            previous_names: T::Array[String],
            following_names: T::Array[String]
          ).void
        end
        def self.insert_section(project, section, previous_names, following_names)
          previous_element = project.element_children.reverse.find { |node| previous_names.include?(node.name) }
          following_element = project.element_children.find { |node| following_names.include?(node.name) }
          if previous_element
            previous_element.add_next_sibling(section)
          elsif following_element
            following_element.add_previous_sibling(section)
          else
            project.add_child(section)
          end
        end
        private_class_method :insert_section

        sig do
          params(
            repositories: Nokogiri::XML::Node,
            document: Nokogiri::XML::Document,
            repository_element_name: String,
            repository_url: String,
            repository_id: String
          ).void
        end
        def self.append_repository(repositories, document, repository_element_name, repository_url, repository_id)
          return if repository_covers_releases?(repositories, repository_element_name, repository_url)

          repository = Nokogiri::XML::Node.new(repository_element_name, document)
          id = Nokogiri::XML::Node.new("id", document)
          id.content = repository_id
          url = Nokogiri::XML::Node.new("url", document)
          url.content = repository_url
          repository.add_child(id)
          repository.add_child(url)
          repositories.add_child(repository)
        end
        private_class_method :append_repository

        sig do
          params(
            repositories: Nokogiri::XML::Node,
            repository_element_name: String,
            repository_url: String
          ).returns(T::Boolean)
        end
        def self.repository_covers_releases?(repositories, repository_element_name, repository_url)
          repositories.xpath("./*[local-name()='#{repository_element_name}']").any? do |repository|
            url = repository.at_xpath("./*[local-name()='url']")&.text
            releases_enabled = repository.at_xpath("./*[local-name()='releases']/*[local-name()='enabled']")&.text
            url == repository_url && (releases_enabled.nil? || releases_enabled.strip.casecmp?("true"))
          end
        end
        private_class_method :repository_covers_releases?

        sig { params(document: Nokogiri::XML::Document).returns(String) }
        def self.next_repository_id(document)
          id_nodes = document.xpath(
            "//*[local-name()='repositories' or local-name()='pluginRepositories']/*" \
            "[local-name()='repository' or local-name()='pluginRepository']/*[local-name()='id']"
          )
          existing_ids = id_nodes.map { |node| node.text.strip }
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
