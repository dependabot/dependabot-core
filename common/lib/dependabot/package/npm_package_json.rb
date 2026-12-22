# typed: strong
# frozen_string_literal: true

require "json"
require "sorbet-runtime"

require "dependabot/dependency_file"
require "dependabot/logger"
require "dependabot/package/npm_package_manager_config"

module Dependabot
  module Package
    class NpmPackageJson
      extend T::Sig

      ObjectHash = T.type_alias { T::Hash[String, Object] }
      CatalogEntries = T.type_alias { T::Hash[String, String] }
      DEPENDENCY_TYPES = %w(dependencies devDependencies optionalDependencies).freeze
      # A link to a registered package (e.g. link:react) is not a local path.
      PATH_DEPENDENCY_STARTS = T.let(
        %w(file: link:. link:/ link:~/ / ./ ../ ~/).freeze,
        [String, String, String, String, String, String, String, String]
      )
      CATALOG_FIELDS = %w(catalog catalogs).freeze

      # Updaters edit the original sections while iterating and need even non-string values.
      sig do
        params(
          json: ObjectHash,
          _block: T.proc.params(name: String, requirement: Object, type: String).void
        ).void
      end
      def self.each_raw_dependency(json, &_block)
        DEPENDENCY_TYPES.each do |type|
          entries = json[type]
          next unless entries

          unless entries.is_a?(Hash) || entries.is_a?(Array)
            raise TypeError, "package.json: #{type} must be an object or array"
          end

          entries.each do |raw_name, requirement|
            name = T.cast(raw_name, Object)
            raise TypeError, "package.json: #{type} keys must be strings" unless name.is_a?(String)

            yield name, T.cast(requirement, Object), type
          end
        end
      end

      sig { params(file: DependencyFile).returns(NpmPackageJson) }
      def self.from_file(file)
        new(T.cast(JSON.parse(T.must(file.content)), Object), file.path)
      end

      sig { params(data: Object, path: String).void }
      def initialize(data, path)
        @path = path
        @data = T.let(object_hash(data, "root"), ObjectHash)
      end

      sig do
        params(_block: T.proc.params(name: String, requirement: String, type: String).void).void
      end
      def each_dependency(&_block)
        DEPENDENCY_TYPES.each do |type|
          next unless @data[type]

          dependency_requirements(type).each do |name, requirement|
            yield name, requirement, type
          end
        end
      end

      sig { params(type: String).returns(T::Hash[String, String]) }
      def dependency_requirements(type)
        value = @data[type]
        return {} if value.nil?

        object_hash(value, type).each_with_object(T.let({}, T::Hash[String, String])) do |(name, requirement), result|
          result[name] = requirement if requirement.is_a?(String)
        end
      end

      sig { returns(T::Hash[String, String]) }
      def resolutions
        value = @data["resolutions"]
        return {} if value.nil?

        result = T.let({}, T::Hash[String, String])
        object_hash(value, "resolutions").each do |name, requirement|
          if requirement.is_a?(String)
            result[name] = requirement
          else
            Dependabot.logger.warn("File fetcher: Skipping dependency \"#{name}\" with value: \"#{requirement}\"")
          end
        end
        result
      end

      sig { returns(T::Array[[String, String]]) }
      def path_dependencies
        dependencies = DEPENDENCY_TYPES.flat_map { |type| dependency_requirements(type).to_a }
        targets = resolutions.map do |glob, value|
          parts = glob.split("/").last(2)
          parts.shift if parts.count == 2 && !T.must(parts.first).start_with?("@")
          [parts.join("/"), value]
        end

        (dependencies + targets).select { |_, value| value.start_with?(*PATH_DEPENDENCY_STARTS) }
      end

      sig { returns(T::Array[String]) }
      def workspace_patterns
        value = @data["workspaces"]
        if value.is_a?(Hash)
          workspaces = object_hash(value, "workspaces")
          %w(packages nohoist).flat_map do |field|
            flattened_workspace_patterns(workspaces[field], "workspaces.#{field}")
          end
        elsif value.is_a?(Array)
          value.each_with_index.map do |pattern, index|
            string_value(T.cast(pattern, Object), "workspaces[#{index}]")
          end
        else
          []
        end
      end

      sig { params(type: String).returns(T.nilable(T::Array[String])) }
      def dependency_names(type)
        value = @data[type]
        object_hash(value, type).keys if value
      end

      sig { returns(T.nilable(String)) }
      def name
        value = @data["name"]
        value if value.is_a?(String)
      end

      sig { returns(T.nilable(String)) }
      def name_for_library_detection
        value = @data["name"]
        return if value.nil?

        string_value(value, "name")
      end

      sig { returns(T::Boolean) }
      def version?
        !!@data["version"]
      end

      sig { returns(T::Boolean) }
      def private?
        !!@data["private"]
      end

      sig { returns(T::Boolean) }
      def description?
        !!@data["description"]
      end

      sig { returns(String) }
      def description
        string_value(@data["description"], "description")
      end

      sig { returns(T::Boolean) }
      def flat?
        !!@data["flat"]
      end

      sig { returns(T::Boolean) }
      def workspaces?
        !!@data["workspaces"]
      end

      sig { returns(NpmPackageManagerConfig) }
      def package_manager_config
        NpmPackageManagerConfig.from_package_json(@data)
      end

      # The default catalog that `catalog:` requirements resolve against.
      sig { returns(CatalogEntries) }
      def catalog
        prefix, fields = catalog_fields
        value = fields["catalog"]
        return {} unless value

        catalog_entries(value, "#{prefix}catalog")
      end

      # Named catalogs that `catalog:<name>` requirements resolve against,
      # keyed by catalog name. `default` extends the default catalog.
      sig { returns(T::Hash[String, CatalogEntries]) }
      def catalogs
        prefix, fields = catalog_fields
        value = fields["catalogs"]
        return {} unless value

        field = "#{prefix}catalogs"
        result = T.let({}, T::Hash[String, CatalogEntries])
        object_hash(value, field).each do |name, entries|
          result[name] = catalog_entries(entries, "#{field}.#{name}")
        end
        result
      end

      # The key of the object Bun reads both catalog fields from, or nil for
      # the root. Bun reads them from `workspaces` when it declares either of
      # them, and ignores the root fields in that case.
      sig { returns(T.nilable(String)) }
      def catalog_container
        workspaces = @data["workspaces"]
        return unless workspaces.is_a?(Hash)

        "workspaces" if CATALOG_FIELDS.any? { |field| object_hash(workspaces, "workspaces").key?(field) }
      end

      private

      sig { params(value: Object, field: String).returns(T::Array[String]) }
      def flattened_workspace_patterns(value, field)
        return [] if value.nil?
        return [string_value(value, field)] unless value.is_a?(Array)

        value.each_with_index.flat_map do |pattern, index|
          flattened_workspace_patterns(T.cast(pattern, Object), "#{field}[#{index}]")
        end
      end

      sig { params(value: Object, field: String).returns(String) }
      def string_value(value, field)
        raise TypeError, "#{@path}: #{field} must be a string" unless value.is_a?(String)

        value
      end

      sig { returns([String, ObjectHash]) }
      def catalog_fields
        container = catalog_container
        return ["", @data] unless container

        ["#{container}.", object_hash(@data[container], container)]
      end

      sig { params(value: Object, field: String).returns(CatalogEntries) }
      def catalog_entries(value, field)
        entries = T.let({}, CatalogEntries)
        object_hash(value, field).each do |name, requirement|
          entries[name] = requirement if requirement.is_a?(String)
        end
        entries
      end

      sig { params(value: Object, field: String).returns(ObjectHash) }
      def object_hash(value, field)
        raise TypeError, "#{@path}: #{field} must be an object" unless value.is_a?(Hash)

        result = T.let({}, ObjectHash)
        value.each do |raw_key, raw_value|
          key = T.cast(raw_key, Object)
          raise TypeError, "#{@path}: #{field} keys must be strings" unless key.is_a?(String)

          result[key] = T.cast(raw_value, Object)
        end
        result
      end
    end
  end
end
