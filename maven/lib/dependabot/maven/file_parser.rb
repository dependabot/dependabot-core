# typed: strict
# frozen_string_literal: true

require "nokogiri"
require "sorbet-runtime"
require "open3"

require "dependabot/dependency"
require "dependabot/file_parsers"
require "dependabot/file_parsers/base"
require "dependabot/maven/version"
require "dependabot/maven/language"
require "dependabot/maven/package_manager"
require "dependabot/errors"

# The best Maven documentation is at:
# - http://maven.apache.org/pom.html
module Dependabot
  module Maven
    # rubocop:disable-next Metrics/ClassLength
    class FileParser < Dependabot::FileParsers::Base
      extend T::Sig

      require "dependabot/file_parsers/base/dependency_set"
      require_relative "file_parser/maven_dependency_parser"
      require_relative "file_parser/property_value_finder"
      require_relative "file_parser/transitive_override_finder"
      require_relative "file_parser/wrapper_mojo"

      # The following "dependencies" are candidates for updating:
      # - The project's parent
      # - Any dependencies (incl. those in dependencyManagement or plugins)
      # - Any plugins (incl. those in pluginManagement)
      # - Any extensions
      DEPENDENCY_SELECTOR = "project > parent, " \
                            "dependencies > dependency, " \
                            "extensions > extension, " \
                            "annotationProcessorPaths > path"
      PLUGIN_SELECTOR     = "plugins > plugin"
      # `<dependencies>` under these elements don't declare a project dependency.
      NON_DECLARING_SECTIONS = %w(dependencyManagement plugin).freeze
      EXTENSION_SELECTOR = "extensions > extension"
      TARGET_SELECTOR = "target > locations > location[type='Maven'] > dependencies > dependency"
      PLUGIN_ARTIFACT_ITEMS_SELECTOR = "plugins > plugin > executions > execution > " \
                                       "configuration > artifactItems > artifactItem"
      # Annotation processor paths and plugin artifact items can take their version
      # from `<dependencyManagement>`, so they count as declarations too.
      DECLARATION_SELECTOR = T.let(
        "dependencies > dependency, annotationProcessorPaths > path, #{PLUGIN_ARTIFACT_ITEMS_SELECTOR}".freeze,
        String
      )

      # Regex to get the property name from a declaration that uses a property
      PROPERTY_REGEX = /\$\{(?<property>.*?)\}/

      sig { override.returns(T::Array[Dependabot::Dependency]) }
      def parse
        if scan_dependency_tree?
          parse_with_transitive_dependencies
        else
          parse_standard_dependencies
        end
      end

      sig { returns(Ecosystem) }
      def ecosystem
        @ecosystem ||= T.let(
          Ecosystem.new(
            name: ECOSYSTEM,
            package_manager: package_manager,
            language: language
          ),
          T.nilable(Ecosystem)
        )
      end

      private

      # Maven's own reparses (update checker, property updater) pass `skip_dependency_tree: true`:
      # they only need declared dependencies, so they skip the expensive scan.
      sig { returns(T::Boolean) }
      def scan_dependency_tree?
        return false if T.cast(options[:skip_dependency_tree], Object) == true

        Dependabot::Experiments.enabled?(:maven_transitive_dependencies)
      end

      # Starts from the XML-only result and adds what `mvn dependency:tree` resolves.
      # If the scan fails, the result is the same as with the experiment off.
      sig { returns(T::Array[Dependabot::Dependency]) }
      def parse_with_transitive_dependencies
        declared = parse_standard_dependencies
        tree = MavenDependencyParser.build_dependency_set(pomfiles, credentials: credentials)
        return declared unless tree

        dependency_set = DependencySet.new(declared)
        tree.dependencies.each do |dep|
          next if internal_dependency_names.include?(dep.name)

          tree.all_versions_for_name(dep.name).each { |version| dependency_set << version }
        end

        dependency_set.dependencies.map do |dep|
          Dependabot::Dependency.new(
            name: dep.name,
            version: dep.version,
            package_manager: "maven",
            requirements: MavenDependencyParser.merge_requirements(dep.requirements),
            metadata: dep.metadata
          )
        end
      end

      sig { returns(T::Array[Dependabot::Dependency]) }
      def parse_standard_dependencies
        dependency_set = DependencySet.new
        pomfiles.each { |pom| dependency_set += pomfile_dependencies(pom) }
        extensionfiles.each { |extension| dependency_set += extensionfile_dependencies(extension) }
        targetfiles.each { |target| dependency_set += targetfile_dependencies(target) }

        add_wrapper_dependencies(dependency_set)

        dependency_set.dependencies
      end

      sig { params(dependency_set: DependencySet).void }
      def add_wrapper_dependencies(dependency_set)
        return unless Dependabot::Experiments.enabled?(:maven_wrapper_updater)

        wrapper_properties_files.each do |properties_file|
          dir = File.dirname(properties_file.name).sub(%r{/?\.mvn/wrapper$}, "")
          dir = "." if dir.empty?
          scripts = wrapper_script_files_for(dir)
          FileParser::WrapperMojo.resolve_dependencies(properties_file, script_files: scripts).each do |dep|
            dependency_set << dep
          end
        end
      end

      sig { returns(Ecosystem::VersionManager) }
      def package_manager
        @package_manager ||= T.let(
          PackageManager.new("NOT-AVAILABLE"),
          T.nilable(Dependabot::Maven::PackageManager)
        )
      end

      sig { returns(T.nilable(Ecosystem::VersionManager)) }
      def language
        @language ||= T.let(
          begin
            Language.new("NOT-AVAILABLE")
          end,
          T.nilable(Dependabot::Maven::Language)
        )
      end

      sig { params(pom: Dependabot::DependencyFile).returns(DependencySet) }
      def pomfile_dependencies(pom)
        dependency_set = DependencySet.new

        errors = T.let([], T::Array[Dependabot::DependencyFileNotEvaluatable])
        doc = Nokogiri::XML(pom.content)
        doc.remove_namespaces!

        plugin_names = collect_plugin_names(pom, doc)

        doc.css(DEPENDENCY_SELECTOR).each do |dependency_node|
          dep = dependency_from_dependency_node(pom, dependency_node, plugin_names)
          dependency_set << dep if dep
        rescue DependencyFileNotEvaluatable => e
          errors << e
        end

        plugin_nodes(doc).each do |dependency_node|
          dep = dependency_from_plugin_node(pom, dependency_node)
          dependency_set << dep if dep
        rescue DependencyFileNotEvaluatable => e
          errors << e
        end

        raise T.must(errors.first) if errors.any? && dependency_set.dependencies.none?

        dependency_set
      end

      sig { params(pom: Dependabot::DependencyFile, doc: Nokogiri::XML::Document).returns(T::Set[String]) }
      def collect_plugin_names(pom, doc)
        plugin_names = Set.new

        plugin_nodes(doc).each do |plugin_node|
          name = plugin_name(plugin_node, pom)
          plugin_names << name if name
        end

        plugin_names
      end

      sig { params(extension: Dependabot::DependencyFile).returns(DependencySet) }
      def extensionfile_dependencies(extension)
        dependency_set = DependencySet.new

        errors = T.let([], T::Array[Dependabot::DependencyFileNotEvaluatable])
        doc = Nokogiri::XML(extension.content)
        doc.remove_namespaces!

        plugin_names = collect_plugin_names(extension, doc)

        doc.css(EXTENSION_SELECTOR).each do |dependency_node|
          dep = dependency_from_dependency_node(extension, dependency_node, plugin_names)
          dependency_set << dep if dep
        rescue DependencyFileNotEvaluatable => e
          errors << e
        end

        raise T.must(errors.first) if errors.any? && dependency_set.dependencies.none?

        dependency_set
      end

      sig { params(target: Dependabot::DependencyFile).returns(DependencySet) }
      def targetfile_dependencies(target)
        dependency_set = DependencySet.new

        errors = T.let([], T::Array[DependencyFileNotEvaluatable])
        doc = Nokogiri::XML(target.content)
        doc.remove_namespaces!

        plugin_names = collect_plugin_names(target, doc)

        doc.css(TARGET_SELECTOR).each do |dependency_node|
          dep = dependency_from_dependency_node(target, dependency_node, plugin_names)
          dependency_set << dep if dep
        rescue DependencyFileNotEvaluatable => e
          errors << e
        end

        raise T.must(errors.first) if errors.any? && dependency_set.dependencies.none?

        dependency_set
      end

      sig do
        params(
          pom: Dependabot::DependencyFile,
          dependency_node: Nokogiri::XML::Element,
          plugin_names: T::Set[String]
        ).returns(T.nilable(Dependabot::Dependency))
      end
      def dependency_from_dependency_node(pom, dependency_node, plugin_names)
        return unless (name = dependency_name(dependency_node, pom))
        return if internal_dependency_names.include?(name)

        is_plugin = plugin_names.include?(name)
        build_dependency(pom, dependency_node, name, is_plugin: is_plugin)
      end

      sig do
        params(
          pom: Dependabot::DependencyFile,
          dependency_node: Nokogiri::XML::Element
        ).returns(T.nilable(Dependabot::Dependency))
      end
      def dependency_from_plugin_node(pom, dependency_node)
        return unless (name = plugin_name(dependency_node, pom))
        return if internal_dependency_names.include?(name)

        build_dependency(pom, dependency_node, name, is_plugin: true)
      end

      sig do
        params(
          pom: Dependabot::DependencyFile,
          dependency_node: Nokogiri::XML::Element,
          name: String,
          is_plugin: T::Boolean
        ).returns(T.nilable(Dependabot::Dependency))
      end
      def build_dependency(pom, dependency_node, name, is_plugin:)
        property_details =
          {
            property_name: version_property_name(dependency_node),
            property_source: property_source(dependency_node, pom)
          }.compact

        Dependency.new(
          name: name,
          version: dependency_version(pom, dependency_node),
          package_manager: "maven",
          requirements: [{
            requirement: dependency_requirement(pom, dependency_node),
            file: pom.name,
            groups: dependency_groups(pom, dependency_node, is_plugin: is_plugin),
            source: nil,
            metadata: {
              packaging_type: packaging_type(pom, dependency_node),
              classifier: dependency_classifier(dependency_node, pom),
              transitive_override: transitive_override?(pom, dependency_node, is_plugin: is_plugin) || nil
            }.merge(property_details).compact
          }]
        )
      end

      # A `<dependencyManagement>` entry (not a BOM import) for an artifact that nothing in its
      # POM lineage declares only sets a transitive version. Tagged with the experiment on, so
      # the update checker can leave it alone outside security updates.
      sig do
        params(
          pom: Dependabot::DependencyFile,
          dependency_node: Nokogiri::XML::Element,
          is_plugin: T::Boolean
        ).returns(T::Boolean)
      end
      def transitive_override?(pom, dependency_node, is_plugin:)
        return false if is_plugin
        return false unless Dependabot::Experiments.enabled?(:maven_transitive_dependencies)
        return false unless dependency_management_node?(dependency_node)
        return false if dependency_scope(pom, dependency_node) == "import"

        key = management_key(dependency_node, pom)
        !key.nil? && transitive_override_finder.override?(pom: pom, key: key)
      end

      sig { params(node: Nokogiri::XML::Node).returns(T::Boolean) }
      def dependency_management_node?(node)
        node.name == "dependency" && node.ancestors.any? { |a| a.name == "dependencyManagement" }
      end

      sig { returns(TransitiveOverrideFinder) }
      def transitive_override_finder
        @transitive_override_finder ||= T.let(
          TransitiveOverrideFinder.new(
            pomfiles: pomfiles,
            declared_keys_by_pom: declared_keys_by_pom,
            property_value_finder: property_value_finder
          ),
          T.nilable(TransitiveOverrideFinder)
        )
      end

      # Management keys of the artifacts each POM declares in a `<dependencies>`
      # section, as an annotation processor path or as a plugin artifact item,
      # excluding `<dependencyManagement>` entries and plugin dependencies.
      sig { returns(T::Hash[String, T::Set[String]]) }
      def declared_keys_by_pom
        pomfiles.to_h do |pom|
          doc = Nokogiri::XML(pom.content)
          doc.remove_namespaces!
          keys = doc.css(DECLARATION_SELECTOR).each_with_object(Set.new) do |node, set|
            next if node.name == "dependency" && node.ancestors.any? { |a| NON_DECLARING_SECTIONS.include?(a.name) }

            key = declared_key(node, pom)
            set << key if key
          end
          [pom.name, keys]
        end
      end

      sig { params(node: Nokogiri::XML::Element, pom: Dependabot::DependencyFile).returns(T.nilable(String)) }
      def declared_key(node, pom)
        management_key(node, pom)
      rescue DependencyFileNotEvaluatable
        nil
      end

      # Maven matches a declaration to a `<dependencyManagement>` entry by groupId, artifactId,
      # type and classifier, so a `test-jar` or classified declaration doesn't use the plain jar entry.
      sig { params(node: Nokogiri::XML::Element, pom: Dependabot::DependencyFile).returns(T.nilable(String)) }
      def management_key(node, pom)
        name = dependency_name(node, pom)
        return unless name

        [name, packaging_type(pom, node), dependency_classifier(node, pom).to_s].join(":")
      end

      sig do
        params(
          dependency_node: Nokogiri::XML::Element,
          pom: Dependabot::DependencyFile
        ).returns(T.nilable(String))
      end
      def dependency_name(dependency_node, pom)
        return unless dependency_node.at_xpath("./groupId")
        return unless dependency_node.at_xpath("./artifactId")

        [
          evaluated_value(
            dependency_node.at_xpath("./groupId").content.strip,
            pom
          ),
          evaluated_value(
            dependency_node.at_xpath("./artifactId").content.strip,
            pom
          )
        ].join(":")
      end

      sig do
        params(dependency_node: Nokogiri::XML::Element, pom: Dependabot::DependencyFile).returns(T.nilable(String))
      end
      def dependency_classifier(dependency_node, pom)
        return unless dependency_node.at_xpath("./classifier")

        evaluated_value(
          dependency_node.at_xpath("./classifier").content.strip,
          pom
        )
      end

      sig do
        params(dependency_node: Nokogiri::XML::Element, pom: Dependabot::DependencyFile).returns(T.nilable(String))
      end
      def plugin_name(dependency_node, pom)
        return unless plugin_group_id(pom, dependency_node)
        return unless dependency_node.at_xpath("./artifactId")

        [
          plugin_group_id(pom, dependency_node),
          evaluated_value(
            dependency_node.at_xpath("./artifactId").content.strip,
            pom
          )
        ].join(":")
      end

      sig { params(pom: Dependabot::DependencyFile, node: Nokogiri::XML::Element).returns(T.nilable(String)) }
      def plugin_group_id(pom, node)
        return "org.apache.maven.plugins" unless node.at_xpath("./groupId")

        evaluated_value(
          node.at_xpath("./groupId").content.strip,
          pom
        )
      end

      sig do
        params(pom: Dependabot::DependencyFile, dependency_node: Nokogiri::XML::Element).returns(T.nilable(String))
      end
      def dependency_version(pom, dependency_node)
        requirement = dependency_requirement(pom, dependency_node)
        return nil unless requirement

        # If a range is specified then we can't tell the exact version
        return nil if requirement.include?(",")

        # Remove brackets if present (and not denoting a range)
        requirement.gsub(/[\(\)\[\]]/, "").strip
      end

      sig do
        params(pom: Dependabot::DependencyFile, dependency_node: Nokogiri::XML::Element).returns(T.nilable(String))
      end
      def dependency_requirement(pom, dependency_node)
        return unless dependency_node.at_xpath("./version")

        version_content = dependency_node.at_xpath("./version").content.strip
        version_content = evaluated_value(version_content, pom)

        version_content.empty? ? nil : version_content
      end

      sig do
        params(
          pom: Dependabot::DependencyFile,
          dependency_node: Nokogiri::XML::Element,
          is_plugin: T::Boolean
        ).returns(T::Array[String])
      end
      def dependency_groups(pom, dependency_node, is_plugin:)
        return ["plugin"] if is_plugin

        dependency_scope(pom, dependency_node) == "test" ? ["test"] : []
      end

      sig { params(pom: Dependabot::DependencyFile, dependency_node: Nokogiri::XML::Element).returns(String) }
      def dependency_scope(pom, dependency_node)
        return "compile" unless dependency_node.at_xpath("./scope")

        scope_content = dependency_node.at_xpath("./scope").content.strip
        scope_content = evaluated_value(scope_content, pom)

        scope_content.empty? ? "compile" : scope_content
      end

      sig { params(pom: Dependabot::DependencyFile, dependency_node: Nokogiri::XML::Element).returns(String) }
      def packaging_type(pom, dependency_node)
        return "pom" if dependency_node.node_name == "parent"
        return "jar" unless dependency_node.at_xpath("./type")

        packaging_type_content = dependency_node.at_xpath("./type")
                                                .content.strip

        evaluated_value(packaging_type_content, pom)
      end

      sig { params(dependency_node: Nokogiri::XML::Element).returns(T.nilable(String)) }
      def version_property_name(dependency_node)
        return unless dependency_node.at_xpath("./version")

        version_content = dependency_node.at_xpath("./version").content.strip
        return unless version_content.match?(PROPERTY_REGEX)

        version_content
          .match(PROPERTY_REGEX)
          .named_captures.fetch("property")
      end

      sig { params(value: String, pom: Dependabot::DependencyFile).returns(String) }
      def evaluated_value(value, pom)
        return value unless value.match?(PROPERTY_REGEX)

        property_name = T.must(value.match(PROPERTY_REGEX))
                         .named_captures.fetch("property")
        property_value = value_for_property(T.must(property_name), pom)

        new_value = value.gsub(value.match(PROPERTY_REGEX).to_s, property_value)
        evaluated_value(new_value, pom)
      end

      sig do
        params(dependency_node: Nokogiri::XML::Element, pom: Dependabot::DependencyFile).returns(T.nilable(String))
      end
      def property_source(dependency_node, pom)
        property_name = version_property_name(dependency_node)
        return unless property_name

        declaring_pom =
          property_value_finder
          .property_details(property_name: property_name, callsite_pom: pom)
          &.fetch(:file)

        return declaring_pom if declaring_pom.is_a?(String)

        msg = "Property not found: #{property_name}"
        raise DependencyFileNotEvaluatable, msg
      end

      sig { params(property_name: String, pom: Dependabot::DependencyFile).returns(String) }
      def value_for_property(property_name, pom)
        value =
          property_value_finder
          .property_details(property_name: property_name, callsite_pom: pom)
          &.fetch(:value)

        return value if value.is_a?(String)

        msg = "Property not found: #{property_name}"
        raise DependencyFileNotEvaluatable, msg
      end

      # Cached, since this can makes calls to the registry (to get property
      # values from parent POMs)
      sig { returns(Dependabot::Maven::FileParser::PropertyValueFinder) }
      def property_value_finder
        @property_value_finder ||= T.let(
          PropertyValueFinder.new(dependency_files: dependency_files, credentials: @credentials),
          T.nilable(Dependabot::Maven::FileParser::PropertyValueFinder)
        )
      end

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      def pomfiles
        @pomfiles ||= T.let(
          dependency_files.select do |f|
            f.name.end_with?(".xml") &&
              !f.name.end_with?("extensions.xml") &&
              maven_project_file?(f)
          end,
          T.nilable(T::Array[Dependabot::DependencyFile])
        )
      end

      sig { params(file: Dependabot::DependencyFile).returns(T::Boolean) }
      def maven_project_file?(file)
        return false unless file.content
        return true unless file.support_file?

        Nokogiri::XML(file.content).root&.name == "project"
      rescue Nokogiri::XML::SyntaxError
        false
      end

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      def extensionfiles
        @extensionfiles ||= T.let(
          dependency_files.select { |f| f.name.end_with?("extensions.xml") },
          T.nilable(T::Array[Dependabot::DependencyFile])
        )
      end

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      def targetfiles
        @targetfiles ||= T.let(
          dependency_files.select { |f| f.name.end_with?(".target") },
          T.nilable(T::Array[Dependabot::DependencyFile])
        )
      end

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      def wrapper_properties_files
        @wrapper_properties_files ||= T.let(
          dependency_files.select { |f| f.name.end_with?("maven-wrapper.properties") },
          T.nilable(T::Array[Dependabot::DependencyFile])
        )
      end

      sig { params(dir: String).returns(T::Array[Dependabot::DependencyFile]) }
      def wrapper_script_files_for(dir)
        script_names = %w(mvnw mvnw.cmd mvnwDebug mvnwDebug.cmd).map do |s|
          dir == "." ? s : "#{dir}/#{s}"
        end
        dependency_files.select { |f| script_names.include?(f.name) }
      end

      sig { returns(T::Array[String]) }
      def internal_dependency_names
        @internal_dependency_names ||= T.let(
          dependency_files.filter_map do |pom|
            doc = Nokogiri::XML(pom.content)
            group_id = doc.at_css("project > groupId") ||
                       doc.at_css("project > parent > groupId")
            artifact_id = doc.at_css("project > artifactId")

            next unless group_id && artifact_id

            [group_id.content.strip, artifact_id.content.strip].join(":")
          end,
          T.nilable(T::Array[String])
        )
      end

      sig { override.void }
      def check_required_files
        raise "No pom.xml!" unless get_original_file("pom.xml")
      end

      sig { params(doc: Nokogiri::XML::Document).returns(Nokogiri::XML::NodeSet) }
      def plugin_nodes(doc)
        doc.css(PLUGIN_SELECTOR, PLUGIN_ARTIFACT_ITEMS_SELECTOR)
      end
    end
  end
end

Dependabot::FileParsers.register("maven", Dependabot::Maven::FileParser)
