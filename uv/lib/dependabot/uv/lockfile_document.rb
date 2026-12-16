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

      class GraphPackage < T::ImmutableStruct
        const :name, T.nilable(String)
        const :version, T.nilable(String)
        const :local_source, T::Boolean
        const :dependencies, T::Array[String]
        const :optional_dependencies, T::Array[String]
        const :dev_dependencies, T::Array[String]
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
          GraphPackage.new(
            name: string_or_nil(package["name"]),
            version: string_or_nil(package["version"]),
            local_source: source.is_a?(Hash) && LOCAL_SOURCE_KEYS.any? { |key| source.key?(key) },
            dependencies: dependency_names(package["dependencies"]),
            optional_dependencies: grouped_dependency_names(package["optional-dependencies"]),
            dev_dependencies: grouped_dependency_names(package["dev-dependencies"])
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
          root_packages.flat_map { |package| package.dependencies + package.optional_dependencies },
          packages_by_name
        )
        development_names = reachable_dependency_names(
          root_packages.flat_map(&:dev_dependencies),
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

      sig { params(entries: Object).returns(T::Array[String]) }
      def dependency_names(entries)
        return [] unless entries.is_a?(Array)

        entries.filter_map do |raw_entry|
          entry = T.cast(raw_entry, Object)
          name = entry.is_a?(Hash) ? T.cast(entry["name"], Object) : entry
          string_or_nil(name)
        end
      end

      sig { params(groups: Object).returns(T::Array[String]) }
      def grouped_dependency_names(groups)
        return [] unless groups.is_a?(Hash)

        groups.values.flat_map { |entries| dependency_names(T.cast(entries, Object)) }
      end

      sig { params(packages: T::Array[GraphPackage]).returns(T::Set[String]) }
      def root_package_names(packages)
        names = workspace_members
        names = packages.filter_map { |package| package.name if package.local_source } if names.empty?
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
          names: T::Array[String],
          packages_by_name: T::Hash[String, T::Array[GraphPackage]]
        ).returns(T::Set[String])
      end
      def reachable_dependency_names(names, packages_by_name)
        dependencies = T.let(Set.new, T::Set[String])
        pending = names.map { |name| normalise_name(name) }

        until pending.empty?
          name = pending.pop
          next unless name
          next unless dependencies.add?(name)

          packages_by_name.fetch(name, []).each do |package|
            pending.concat(package.dependencies + package.optional_dependencies + package.dev_dependencies)
          end
        end

        dependencies
      end

      sig { params(name: String).returns(String) }
      def normalise_name(name)
        NameNormaliser.normalise(name)
      end
    end
  end
end
