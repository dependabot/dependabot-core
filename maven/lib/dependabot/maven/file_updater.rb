# typed: strict
# frozen_string_literal: true

require "nokogiri"
require "rexml/document"
require "sorbet-runtime"
require "dependabot/file_updaters"
require "dependabot/file_updaters/base"
require "dependabot/experiments"
require "dependabot/maven/distributions"

module Dependabot
  module Maven
    class FileUpdater < Dependabot::FileUpdaters::Base # rubocop:disable Metrics/ClassLength
      XML_TERMINATORS = T.let(
        { "<!--" => "-->", "<?" => "?>", "<![CDATA[" => "]]>" }.freeze,
        T::Hash[String, String]
      )

      XML_TAG_SCANNER = %r{
        <!--.*?-->
        |<\?.*?\?>
        |<!\[CDATA\[.*?\]\]>
        |<(/?)[^\s>/!?](?:"[^"]*"|'[^']*'|[^>"'])*?(/?)>
      }mx

      extend T::Sig

      require_relative "file_updater/declaration_finder"
      require_relative "file_updater/dependency_management_locator"
      require_relative "file_updater/dependency_requirement_scopes"
      require_relative "file_updater/property_value_updater"
      require_relative "file_updater/wrapper_repository_configurer"
      require_relative "file_updater/wrapper_updater"

      IndentConfig = T.type_alias do
        { base: String, is_tabs: T::Boolean, levels: T::Hash[Symbol, String] }
      end

      sig { override.returns(T::Array[Dependabot::DependencyFile]) }
      def updated_dependency_files
        all_updated = collect_wrapper_updates + collect_pom_updates
        raise no_files_changed_error("No files changed!") if all_updated.none?

        all_updated
      end

      private

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      def collect_wrapper_updates
        return [] unless Dependabot::Experiments.enabled?(:maven_wrapper_updater)

        updated = T.let([], T::Array[Dependabot::DependencyFile])
        # Group the distribution-type dependencies by the wrapper they belong to (its properties
        # file). Each wrapper is regenerated exactly once, so a grouped distribution + wrapper-plugin
        # update produces a single coherent set of files instead of duplicates, and module wrappers
        # are updated in place rather than at the repo root.
        dependency_requirement_scopes.wrapper_groups.each do |properties_name, group|
          buildfile = build_file_for_wrapper(properties_name)
          next unless buildfile

          representative = group.find { |d| d.name == Distributions::MAVEN_DISTRIBUTION_PACKAGE } || T.must(group.first)
          dist_version = resolve_group_version(group, Distributions::MAVEN_DISTRIBUTION_PACKAGE, :distribution_version)
          wrap_version = resolve_group_version(group, Distributions::MAVEN_WRAPPER_PACKAGE, :wrapper_version)
          wu = WrapperUpdater.new(
            dependency_files: dependency_files,
            dependency: representative,
            credentials: credentials,
            distribution_version: dist_version,
            wrapper_version: wrap_version
          )
          updated += wu.update_files(buildfile)
        end
        updated
      end

      # Finds the pom.xml that owns a wrapper, so the native command runs in the wrapper's directory.
      sig { params(properties_name: T.nilable(String)).returns(T.nilable(Dependabot::DependencyFile)) }
      def build_file_for_wrapper(properties_name)
        dir = File.dirname(properties_name.to_s).sub(%r{/?\.mvn/wrapper\z}, "")
        pom_name = dir.empty? ? "pom.xml" : File.join(dir, "pom.xml")
        dependency_files.find { |f| f.name == pom_name } ||
          dependency_files.find { |f| f.name == "pom.xml" }
      end

      # Resolves the effective version for a group, preferring the dependency that actually owns the
      # coordinate (so a grouped update uses each dependency's own new version) and falling back to the
      # unchanged value carried on any group member.
      sig do
        params(group: T::Array[Dependabot::Dependency], package: String, metadata_key: Symbol)
          .returns(T.nilable(String))
      end
      def resolve_group_version(group, package, metadata_key)
        owner = group.find { |d| d.name == package }
        version_from_metadata(owner, metadata_key) ||
          group.filter_map { |d| version_from_metadata(d, metadata_key) }.first
      end

      sig { params(dep: T.nilable(Dependabot::Dependency), key: Symbol).returns(T.nilable(String)) }
      def version_from_metadata(dep, key)
        return nil unless dep

        dep.requirements.filter_map { |requirement| requirement.metadata_string(key.to_s) }.first
      end

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      def collect_pom_updates
        # Loop through each of the changed requirements, applying changes to
        # all Maven dependency files for that change. Note that the logic is
        # different here to other package managers because Maven has property
        # inheritance across files
        updated_files = T.let(dependency_files.dup, T::Array[Dependabot::DependencyFile])
        dependencies.each do |dependency|
          pom_dependency = dependency_requirement_scopes.pom_dependency(dependency)
          next unless pom_dependency

          updated_files = update_files_for_dependency(
            original_files: updated_files,
            dependency: pom_dependency
          )
        end
        updated_files.select! { |f| f.name.end_with?(".xml", ".target") }
        updated_files.reject! { |f| dependency_files.include?(f) }

        updated_files
      end

      sig { returns(DependencyRequirementScopes) }
      def dependency_requirement_scopes
        DependencyRequirementScopes.new(dependencies: dependencies)
      end

      sig { override.void }
      def check_required_files
        raise "No pom.xml!" unless get_original_file("pom.xml")
      end

      # rubocop:disable Metrics/AbcSize
      sig do
        params(
          original_files: T::Array[Dependabot::DependencyFile],
          dependency: Dependabot::Dependency
        )
          .returns(T::Array[Dependabot::DependencyFile])
      end
      def update_files_for_dependency(original_files:, dependency:)
        files = original_files.dup

        # Loop through each changed requirement and update the files
        changed_requirement_pairs(dependency).each do |new_req, old_req|
          raise "Bad req match" unless new_req.file == T.must(old_req).file
          next if new_req.requirement == T.must(old_req).requirement

          file_name = T.must(new_req.file || new_req.metadata_string("pom_file"))
          if new_req.metadata_string("property_name")
            files = update_pomfiles_for_property_change(files, new_req)
            pom = files.find { |f| f.name == file_name }
            files[T.must(files.index(pom))] =
              remove_property_suffix_in_pom(dependency, T.must(pom), T.must(old_req))
          else
            file = files.find { |f| f.name == file_name }
            files[T.must(files.index(file))] =
              update_version_in_file(dependency, T.must(file), T.must(old_req), new_req)
          end
        end

        files
      end
      # rubocop:enable Metrics/AbcSize

      # Requirement order is preserved, so new/old pairs zip together. One rewrite changes every XML
      # entry that matches it, so pairs that differ only in other metadata (the override tag, or what
      # the dependency tree scan merged into one of them) collapse into one.
      sig { params(dependency: Dependency).returns(T::Array[[DependencyRequirement, T.nilable(DependencyRequirement)]]) }
      def changed_requirement_pairs(dependency)
        dependency.requirements.zip(dependency.previous_requirements.to_a).reject { |new, old| new == old }
                  .uniq { |pair| pair.map { |req| req && DeclarationFinder.match_key(req) } }
      end

      sig do
        params(
          pomfiles: T::Array[Dependabot::DependencyFile],
          req: Dependabot::DependencyRequirement
        )
          .returns(T::Array[Dependabot::DependencyFile])
      end
      def update_pomfiles_for_property_change(pomfiles, req)
        property_name = T.must(req.metadata_string("property_name"))

        PropertyValueUpdater.new(dependency_files: pomfiles)
                            .update_pomfiles_for_property_change(
                              property_name: property_name,
                              callsite_pom: T.must(pomfiles.find { |f| f.name == req.file }),
                              updated_value: T.must(req.requirement_string)
                            )
      end

      sig do
        params(
          dependency: Dependabot::Dependency,
          file: Dependabot::DependencyFile,
          previous_req: Dependabot::DependencyRequirement,
          requirement: Dependabot::DependencyRequirement
        )
          .returns(Dependabot::DependencyFile)
      end
      def update_version_in_file(dependency, file, previous_req, requirement)
        updated_content = T.must(file.content)
        original_file_declarations = original_file_declarations(dependency, previous_req)

        if original_file_declarations.any?
          # If the file already has a declaration for this dependency, we
          # update the existing declaration with the new version.
          original_file_declarations.each do |old_dec|
            updated_content = updated_content.gsub(old_dec) do
              updated_file_declaration(old_dec, previous_req, requirement)
            end
          end
        else
          # If the file does not have a declaration for this dependency, we
          # add a new declaration for it.
          updated_content = add_new_declaration(updated_content, dependency, requirement)
        end

        raise "Expected content to change!" if updated_content == file.content

        updated_file(file: file, content: updated_content)
      end

      sig do
        params(
          content: String,
          dependency: Dependabot::Dependency,
          requirement: Dependabot::DependencyRequirement
        ).returns(String)
      end
      def add_new_declaration(content, dependency, requirement) # rubocop:disable Metrics/AbcSize
        doc = REXML::Document.new(content)
        project = doc.root
        raise "<project> element not found in the XML content" unless project&.name == "project"

        # Detect indentation of the file from indentation of the project tag children
        indentation_config = detect_indentation_config(project)

        dependency_management, dependency_management_created = ensure_dependency_management_element(
          project,
          indentation_config
        )
        dependencies, dependencies_created = ensure_dependencies_element(dependency_management, indentation_config)

        if dependencies.children.last&.to_s&.start_with?("\n")
          dependencies.children.last.value = "\n#{indentation_config[:levels][:dependencies]}"
        else
          dependencies.add_text("\n#{indentation_config[:levels][:dependencies]}")
        end

        # Create the dependency element with the required fields, adding the appropriate indentation as text nodes
        add_dependency_entry(
          dependency,
          requirement,
          dependencies,
          indentation_config[:levels][:dependency],
          indentation_config[:levels][:dependencies]
        )

        # Close all sections with appropriate indentation
        dependencies.add_text("\n#{indentation_config[:levels][:dependency_management]}")
        dependency_management.add_text("\n#{indentation_config[:levels][:base]}") if dependencies_created

        range = DependencyManagementLocator.new(content).replacement_range(
          project_name: project.expanded_name,
          element_name: dependency_management.expanded_name
        )
        replacement = dependency_management.to_s
        replacement = "\n#{indentation_config[:levels][:base]}#{replacement}\n" if dependency_management_created

        T.must(content.byteslice(0...range.begin)) + replacement + T.must(content.byteslice(range.end..))
      end

      sig do
        params(
          dep: Dependabot::Dependency,
          pom: Dependabot::DependencyFile,
          req: Dependabot::DependencyRequirement
        )
          .returns(Dependabot::DependencyFile)
      end
      def remove_property_suffix_in_pom(dep, pom, req)
        updated_content = T.must(pom.content)

        original_file_declarations(dep, req).each do |old_declaration|
          updated_content = updated_content.gsub(old_declaration) do |old_dec|
            version_string =
              old_dec.match(%r{(?<=\<version\>).*(?=\</version\>)})
            cleaned_version_string = version_string.to_s.gsub(/(?<=\}).*/, "")

            old_dec.gsub(
              "<version>#{version_string}</version>",
              "<version>#{cleaned_version_string}</version>"
            )
          end
        end

        updated_file(file: pom, content: updated_content)
      end

      sig do
        params(
          dependency: Dependabot::Dependency,
          requirement: Dependabot::DependencyRequirement
        )
          .returns(T::Array[String])
      end
      def original_file_declarations(dependency, requirement)
        declaration_finder(dependency, requirement).declaration_strings
      end

      sig do
        params(
          dependency: Dependabot::Dependency,
          requirement: Dependabot::DependencyRequirement
        )
          .returns(DeclarationFinder)
      end
      def declaration_finder(dependency, requirement)
        @declaration_finders ||= T.let({}, T.nilable(T::Hash[Integer, DeclarationFinder]))
        @declaration_finders[dependency.hash + requirement.hash] =
          DeclarationFinder.new(
            dependency: dependency,
            declaring_requirement: requirement,
            dependency_files: dependency_files
          )
      end

      sig do
        params(
          old_declaration: String,
          previous_req: Dependabot::DependencyRequirement,
          requirement: Dependabot::DependencyRequirement
        )
          .returns(String)
      end
      def updated_file_declaration(old_declaration, previous_req, requirement)
        original_req_string = T.must(previous_req.requirement_string)

        filler = /(?:\s|<!--(?:(?!-->).)*-->|<\?(?:(?!\?>).)*\?>)*/m
        own_version = %r{
          (<(?:[\w.-]+:)?version(?:\s(?:"[^"]*"|'[^']*'|[^>"'])*)?>#{filler}(?:<!\[CDATA\[\s*)?)
          #{Regexp.quote(original_req_string)}
          ((?:\s*\]\]>)?#{filler}</(?:[\w.-]+:)?version\s*>)
        }mx

        # Only rewrite the declaration's own <version> child; nested elements
        # (e.g. plugin <configuration>) may contain the same text.
        old_declaration.gsub(own_version) do
          match = T.must(Regexp.last_match)
          prefix = old_declaration[0...match.begin(0)].to_s
          next match[0].to_s if inside_comment_or_cdata?(prefix) || element_depth(prefix) != 1

          "#{match[1]}#{requirement.requirement_string}#{match[2]}"
        end
      end

      sig { params(xml_prefix: String).returns(T::Boolean) }
      def inside_comment_or_cdata?(xml_prefix)
        pos = 0
        while (match = xml_prefix.match(/<!--|<\?|<!\[CDATA\[/, pos))
          terminator = XML_TERMINATORS.fetch(match[0].to_s)
          finish = xml_prefix.index(terminator, match.end(0))
          return true unless finish

          pos = finish + terminator.length
        end
        false
      end

      sig { params(xml_prefix: String).returns(Integer) }
      def element_depth(xml_prefix)
        depth = 0
        xml_prefix.scan(XML_TAG_SCANNER) do |closing, self_closing|
          next if Regexp.last_match(0).to_s.start_with?("<!", "<?")

          if closing == "/" then depth -= 1
          elsif self_closing.to_s.empty? then depth += 1
          end
        end
        depth
      end

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      def original_pomfiles
        @original_pomfiles ||= T.let(
          dependency_files.select { |f| f.name.end_with?("pom.xml") },
          T.nilable(T::Array[Dependabot::DependencyFile])
        )
      end

      sig do
        params(
          project: REXML::Element,
          indent_config: IndentConfig
        ).returns([REXML::Element, T::Boolean])
      end
      def ensure_dependency_management_element(project, indent_config)
        dependency_management = project.get_elements("dependencyManagement").first
        is_created = false

        unless dependency_management
          project.add_text("\n#{indent_config[:levels][:base]}")
          dependency_management = REXML::Element.new("dependencyManagement", project)
          is_created = true
        end

        [dependency_management, is_created]
      end

      sig do
        params(
          dependency_management: REXML::Element,
          indent_config: IndentConfig
        ).returns([REXML::Element, T::Boolean])
      end
      def ensure_dependencies_element(dependency_management, indent_config)
        dependencies = dependency_management.get_elements("dependencies").first
        is_created = false

        unless dependencies
          dependency_management.add_text("\n#{indent_config[:levels][:dependency_management]}")
          dependencies = REXML::Element.new("dependencies", dependency_management)
          is_created = true
        end

        [dependencies, is_created]
      end

      sig do
        params(
          dependency: Dependabot::Dependency,
          requirement: Dependabot::DependencyRequirement,
          dependencies_node: REXML::Element,
          current_indentation_level: String,
          parent_indentation_level: String
        ).void
      end
      def add_dependency_entry(
        dependency,
        requirement,
        dependencies_node,
        current_indentation_level,
        parent_indentation_level
      )
        dependency_node = REXML::Element.new("dependency", dependencies_node)
        dependency_node.add_text("\n#{current_indentation_level}")
        group_id = REXML::Element.new("groupId", dependency_node)
        group_id.text = dependency.name.split(":").first
        dependency_node.add_text("\n#{current_indentation_level}")
        artifact_id = REXML::Element.new("artifactId", dependency_node)
        artifact_id.text = dependency.name.split(":").last
        dependency_node.add_text("\n#{current_indentation_level}")
        version = REXML::Element.new("version", dependency_node)
        version.text = T.must(requirement.requirement_string)
        dependency_node.add_text("\n#{parent_indentation_level}")
      end

      sig { params(base_indentation: String, is_tabs: T::Boolean).returns(Integer) }
      def get_indent_size(base_indentation, is_tabs)
        if is_tabs
          indent_size = base_indentation.to_s.scan(/\t+$/).length
          indent_size.positive? ? indent_size : 1
        else
          base_indentation.to_s.scan(/ +$/).last&.length || 2
        end
      end

      sig { params(project: REXML::Element).returns(IndentConfig) }
      def detect_indentation_config(project)
        sample_indent = project.children.find do |child|
          child.to_s.match?(/\n(\t+| +)$/)
        end&.to_s&.match(/\n(\t+| +)$/)&.[](1)

        base_indent = sample_indent || "  "

        {
          base: base_indent,
          is_tabs: base_indent.include?("\t"),
          levels: {
            base: base_indent,
            dependency_management: base_indent + base_indent,
            dependencies: base_indent + base_indent + base_indent,
            dependency: base_indent + base_indent + base_indent + base_indent
          }
        }
      end
    end
  end
end

Dependabot::FileUpdaters.register("maven", Dependabot::Maven::FileUpdater)
