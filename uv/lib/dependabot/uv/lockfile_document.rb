# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "toml-rb"

require "dependabot/dependency_file"
require "dependabot/uv/name_normaliser"

module Dependabot
  module Uv
    class LockfileDocument
      extend T::Sig

      LOCAL_SOURCE_KEYS = %w(virtual editable directory).freeze

      class GraphDependency < T::ImmutableStruct
        const :name, String
        const :extras, T::Array[String]
        const :version, T.nilable(String)
        const :source, T.nilable(String)
      end

      class GraphPackage < T::ImmutableStruct
        const :name, T.nilable(String)
        const :version, T.nilable(String)
        const :source, T.nilable(String)
        const :local_source, T::Boolean
        const :workspace_root, T::Boolean
        const :dependencies, T::Array[GraphDependency]
        const :optional_dependency_groups, T::Hash[String, T::Array[GraphDependency]]
        const :dev_dependencies, T::Array[GraphDependency]
      end

      class LockedPackage < T::ImmutableStruct
        const :name, String
        const :version, String
      end

      sig { params(file: Dependabot::DependencyFile).returns(LockfileDocument) }
      def self.from_file(file)
        new(data: T.cast(TomlRB.parse(T.must(file.content)), Object), context: file.path)
      end

      sig { params(data: Object, context: String).void }
      def initialize(data:, context:)
        @context = context
        @data = T.let(object_hash(data), T::Hash[String, Object])
      end

      sig { returns(T::Array[String]) }
      def workspace_members
        manifest = @data["manifest"]
        return [] unless manifest.is_a?(Hash)

        members = T.cast(manifest["members"], Object)
        return [] unless members.is_a?(Array)

        members.filter_map { |member| string_or_nil(T.cast(member, Object)) }
      end

      sig { returns(T::Array[GraphPackage]) }
      def graph_packages
        package_entries.filter_map do |entry|
          next unless entry.is_a?(Hash)

          package = object_hash(entry)
          source = package["source"]
          optional_dependency_groups = dependency_edge_groups(package["optional-dependencies"])
          dev_dependency_groups = dependency_edge_groups(package["dev-dependencies"])
          GraphPackage.new(
            name: string_or_nil(package["name"]),
            version: string_or_nil(package["version"]),
            source: source_identity(source),
            local_source: source.is_a?(Hash) && LOCAL_SOURCE_KEYS.any? { |key| source.key?(key) },
            workspace_root: workspace_root?(source),
            dependencies: dependency_edges(package["dependencies"]),
            optional_dependency_groups: optional_dependency_groups,
            dev_dependencies: dev_dependency_groups.values.flatten
          )
        end
      end

      sig { returns(T::Set[String]) }
      def development_dependency_names
        return T.let(Set.new, T::Set[String]) if object_package_section?

        packages = graph_packages
        root_names = root_package_names(packages)
        root_packages = packages.select do |package|
          name = package.name
          name && root_names.include?(normalise_name(name))
        end
        packages_by_name = package_index(packages, root_names)
        production_names = reachable_dependency_names(
          root_packages.flat_map do |package|
            package.dependencies + package.optional_dependency_groups.values.flatten
          end,
          packages_by_name
        )
        development_names = reachable_dependency_names(
          manifest_dependency_group_edges + root_packages.flat_map(&:dev_dependencies),
          packages_by_name
        )

        development_names.subtract(production_names)
      end

      sig { params(block: T.proc.params(package: LockedPackage).void).void }
      def each_dependency(&block)
        # The file parser historically skips the pairs yielded by an object-shaped package section.
        return if object_package_section?

        package_entries.each_with_index do |entry, index|
          next unless entry.is_a?(Hash)

          package = object_hash(entry)
          name = package["name"]
          version = package["version"]
          next unless name && version

          yield(LockedPackage.new(
            name: string(name, "package[#{index}].name"),
            version: string(version, "package[#{index}].version")
          ))
        end
      end

      sig { returns(T::Array[LockedPackage]) }
      def resolution_packages
        return [] if @data["package"].nil?

        package_entries.each_with_index.filter_map do |entry, index|
          # String#[] cannot produce a valid version from the "version" lookup.
          next if entry.is_a?(String)

          package = object_hash(entry)
          name = optional_string(package["name"], "package[#{index}].name")
          version = optional_string(package["version"], "package[#{index}].version")
          next unless name && version

          LockedPackage.new(name: name, version: version)
        end
      end

      private

      sig { returns(T::Boolean) }
      def object_package_section?
        @data["package"].is_a?(Hash)
      end

      sig { returns(T::Array[Object]) }
      def package_entries
        packages = @data.fetch("package", [])
        raise TypeError, "#{@context} package must be an array" unless packages.is_a?(Array)

        packages.map { |entry| T.cast(entry, Object) }
      end

      sig { params(value: Object).returns(T::Hash[String, Object]) }
      def object_hash(value)
        raise TypeError, "#{@context} must be an object" unless value.is_a?(Hash)

        value.to_h do |raw_key, raw_value|
          key = T.cast(raw_key, Object)
          raise TypeError, "#{@context} keys must be strings" unless key.is_a?(String)

          [key, T.cast(raw_value, Object)]
        end
      end

      sig { params(value: Object).returns(T.nilable(String)) }
      def string_or_nil(value)
        value if value.is_a?(String)
      end

      sig { params(value: Object, field: String).returns(T.nilable(String)) }
      def optional_string(value, field)
        return if value.nil?

        string(value, field)
      end

      sig { params(value: Object, field: String).returns(String) }
      def string(value, field)
        return value if value.is_a?(String)

        raise TypeError, "#{@context} #{field} must be a string"
      end

      sig { params(packages: T::Array[GraphPackage]).returns(T::Set[String]) }
      def root_package_names(packages)
        names = workspace_members
        names = packages.filter_map { |package| package.name if package.workspace_root } if names.empty?
        names.to_set { |name| normalise_name(name) }
      end

      sig do
        params(
          packages: T::Array[GraphPackage],
          root_names: T::Set[String]
        ).returns(T::Hash[String, T::Array[GraphPackage]])
      end
      def package_index(packages, root_names)
        packages.each_with_object(T.let({}, T::Hash[String, T::Array[GraphPackage]])) do |package, index|
          name = package.name
          next unless name

          normalized_name = normalise_name(name)
          next if root_names.include?(normalized_name)

          (index[normalized_name] ||= []) << package
        end
      end

      sig do
        params(
          edges: T::Array[GraphDependency],
          packages_by_name: T::Hash[String, T::Array[GraphPackage]]
        ).returns(T::Set[String])
      end
      def reachable_dependency_names(edges, packages_by_name)
        dependencies = T.let(Set.new, T::Set[String])
        expanded_packages = T.let(Set.new, T::Set[String])
        expanded_extras = T.let({}, T::Hash[String, T::Set[String]])
        pending = edges.dup

        until pending.empty?
          edge = pending.pop
          next unless edge

          name = normalise_name(edge.name)
          dependencies << name
          matching_packages = packages_by_name.fetch(name, []).select do |package|
            edge_matches_package?(edge, package)
          end
          matching_packages.each do |package|
            pending.concat(reachable_package_dependencies(edge, package, expanded_packages, expanded_extras))
          end
        end

        dependencies
      end

      sig do
        params(
          edge: GraphDependency,
          package: GraphPackage,
          expanded_packages: T::Set[String],
          expanded_extras: T::Hash[String, T::Set[String]]
        ).returns(T::Array[GraphDependency])
      end
      def reachable_package_dependencies(edge, package, expanded_packages, expanded_extras)
        identity = package_identity(package)
        known_extras = expanded_extras[identity] ||= T.let(Set.new, T::Set[String])
        new_extras = unexpanded_extras(edge.extras, known_extras)
        expand_package = !expanded_packages.add?(identity).nil?
        known_extras.merge(new_extras)
        return [] unless expand_package || new_extras.any?

        package_dependencies(package, new_extras, expand_package)
      end

      sig do
        params(edge: GraphDependency, package: GraphPackage).returns(T::Boolean)
      end
      def edge_matches_package?(edge, package)
        (edge.version.nil? || edge.version == package.version) &&
          (edge.source.nil? || edge.source == package.source)
      end

      sig { params(package: GraphPackage).returns(String) }
      def package_identity(package)
        [package.name, package.version, package.source].inspect
      end

      sig do
        params(
          package: GraphPackage,
          extras: T::Array[String],
          expand: T::Boolean
        ).returns(T::Array[GraphDependency])
      end
      def package_dependencies(package, extras, expand)
        edges = expand ? package.dependencies.dup : []
        package.optional_dependency_groups.each do |group, optional_edges|
          edges.concat(optional_edges) if extras.include?(normalise_name(group))
        end
        edges
      end

      sig do
        params(extras: T::Array[String], expanded_extras: T::Set[String]).returns(T::Array[String])
      end
      def unexpanded_extras(extras, expanded_extras)
        extras.map { |extra| normalise_name(extra) }.reject { |extra| expanded_extras.include?(extra) }
      end

      sig { params(entries: Object).returns(T::Array[GraphDependency]) }
      def dependency_edges(entries)
        return [] unless entries.is_a?(Array)

        entries.filter_map { |entry| graph_dependency(T.cast(entry, Object)) }
      end

      sig { params(entry: Object).returns(T.nilable(GraphDependency)) }
      def graph_dependency(entry)
        return GraphDependency.new(name: entry, extras: [], version: nil, source: nil) if entry.is_a?(String)
        return unless entry.is_a?(Hash)

        fields = object_hash(entry)
        name = string_or_nil(fields["name"])
        return unless name

        GraphDependency.new(
          name: name,
          extras: string_array(fields["extra"] || fields["extras"]),
          version: string_or_nil(fields["version"]),
          source: source_identity(fields["source"])
        )
      end

      sig { params(groups: Object).returns(T::Hash[String, T::Array[GraphDependency]]) }
      def dependency_edge_groups(groups)
        return {} unless groups.is_a?(Hash)

        groups = object_hash(groups)
        groups.each_with_object(
          T.let({}, T::Hash[String, T::Array[GraphDependency]])
        ) do |(key, entries), result|
          result[key] = dependency_edges(entries)
        end
      end

      sig { returns(T::Array[GraphDependency]) }
      def manifest_dependency_group_edges
        manifest = @data["manifest"]
        return [] unless manifest.is_a?(Hash)

        dependency_edge_groups(T.cast(manifest["dependency-groups"], Object)).values.flatten
      end

      sig { params(value: Object).returns(T::Array[String]) }
      def string_array(value)
        return [] unless value.is_a?(Array)

        value.filter_map { |item| string_or_nil(T.cast(item, Object)) }
      end

      sig { params(source: Object).returns(T::Boolean) }
      def workspace_root?(source)
        return false unless source.is_a?(Hash)

        source_fields = object_hash(source)
        %w(virtual editable).any? { |key| source_fields[key] == "." }
      end

      sig { params(source: Object).returns(T.nilable(String)) }
      def source_identity(source)
        return unless source.is_a?(Hash)

        object_hash(source).sort.to_h.to_s
      end

      sig { params(name: String).returns(String) }
      def normalise_name(name)
        NameNormaliser.normalise(name)
      end
    end
  end
end
