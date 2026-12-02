# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "toml-rb"

require "dependabot/dependency_file"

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

      sig { returns(T::Boolean) }
      def package_section_is_object?
        @data["package"].is_a?(Hash)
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

      # uv records workspace roots in [manifest].members. Older single-member lockfiles
      # omit that table, so fall back to local package sources.
      sig { returns(T::Array[String]) }
      def root_package_names
        members = workspace_members
        return members unless members.empty?

        graph_packages.filter_map { |package| package.name if package.local_source }.uniq
      end

      # Mirrors uv's lock export semantics: runtime dependencies and all optional-dependency
      # groups are direct runtime dependencies; development groups are direct development deps.
      sig { returns([T::Array[String], T::Array[String]]) }
      def direct_dependency_names
        runtime_dependencies = []
        development_dependencies = []
        roots = root_package_names

        graph_packages.each do |package|
          next unless package.name && roots.include?(package.name)

          runtime_dependencies.concat(package.dependencies)
          runtime_dependencies.concat(package.optional_dependencies)
          development_dependencies.concat(package.dev_dependencies)
        end

        [runtime_dependencies.uniq, development_dependencies.uniq]
      end

      sig { params(block: T.proc.params(package: LockedPackage).void).void }
      def each_dependency(&block)
        # The file parser historically skips the pairs yielded by an object-shaped package section.
        return if @data["package"].is_a?(Hash)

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
    end
  end
end
