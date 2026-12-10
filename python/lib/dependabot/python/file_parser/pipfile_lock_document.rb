# typed: strong
# frozen_string_literal: true

require "json"
require "sorbet-runtime"

require "dependabot/dependency_file"
require "dependabot/errors"
require "dependabot/python/file_parser"
require "dependabot/python/file_parser/pipfile_document"

module Dependabot
  module Python
    class FileParser < Dependabot::FileParsers::Base
      class PipfileLockDocument
        extend T::Sig

        class PreservedMetadata < T::ImmutableStruct
          const :requires, Object
          const :sources, Object
        end

        sig { params(file: Dependabot::DependencyFile).returns(PipfileLockDocument) }
        def self.from_file(file)
          new(data: T.cast(JSON.parse(T.must(file.content)), Object), context: file.path)
        rescue JSON::ParserError
          raise Dependabot::DependencyFileNotParseable, file.path
        end

        sig { params(data: Object, context: String).void }
        def initialize(data:, context:)
          @data = T.let(PyprojectValueParser.object_hash(data, context), PyprojectValueParser::ObjectHash)
          @context = context
        end

        sig { params(group: String).returns(T::Array[PipfileDocument::Entry]) }
        def entries(group)
          entries = section(group)
          return [] unless entries

          entries.filter_map do |name, value|
            next unless value.is_a?(String) || value.is_a?(Hash)

            PipfileDocument::Entry.new(name: name, value: value, context: "#{@context} #{group} entry")
          end
        end

        sig { params(group: String, name: String).returns(T.nilable(String)) }
        def version_for(group, name)
          value = section(group)&.[](name)
          return if value.nil? || value.is_a?(Array)

          unless value.is_a?(String) || value.is_a?(Hash)
            raise TypeError, "#{@context} #{group} entry must be a string, object, or array"
          end

          PipfileDocument::Entry.new(name: name, value: value, context: "#{@context} #{group} entry").lookup_version
        end

        sig { params(group: String).returns(T::Array[String]) }
        def dependency_names(group)
          value = @data[group]
          value.nil? ? [] : object_value(value, group).keys
        end

        sig { returns(T::Array[String]) }
        def dependency_indexes
          indexes = T.let([], T::Array[String])
          FileParser::DEPENDENCY_GROUP_KEYS.each do |keys|
            section_data = section(keys.fetch(:lockfile))
            next unless section_data

            section_data.each_value do |entry|
              next unless entry.is_a?(Hash)

              index = entry["index"]
              case index
              when String then indexes << index
              end
            end
          end
          indexes.uniq
        end

        sig do
          params(
            metadata: PreservedMetadata,
            updated_lockfile: PipfileLockDocument,
            current_sources: T::Array[T::Hash[String, Object]]
          ).returns(PreservedMetadata)
        end
        def metadata_with_updated_sources(metadata:, updated_lockfile:, current_sources:)
          sources = reconciled_sources(
            original_sources: metadata.sources,
            current_sources: current_sources,
            referenced_indexes: updated_lockfile.dependency_indexes
          )
          return metadata if sources == metadata.sources

          PreservedMetadata.new(requires: metadata.requires, sources: sources)
        end

        sig { returns(PreservedMetadata) }
        def preserved_metadata
          fields = metadata
          PreservedMetadata.new(requires: fields["requires"], sources: fields["sources"])
        end

        sig { params(metadata: PreservedMetadata, checksum: String).returns(String) }
        def restored_content(metadata:, checksum:)
          fields = self.metadata
          hash = object_value(fields["hash"], "_meta.hash")
          hash["sha256"] = checksum
          fields["hash"] = hash
          fields["requires"] = metadata.requires
          fields["sources"] = metadata.sources

          JSON.pretty_generate(@data.merge("_meta" => fields), indent: "    ")
              .gsub(/\{\n\s*\}/, "{}")
              .gsub(/\}\z/, "}\n")
        end

        private

        sig do
          params(
            original_sources: Object,
            current_sources: T::Array[T::Hash[String, Object]],
            referenced_indexes: T::Array[String]
          ).returns(Object)
        end
        def reconciled_sources(original_sources:, current_sources:, referenced_indexes:)
          sources = T.let([], T::Array[T::Hash[String, Object]])
          case original_sources
          when NilClass
            nil
          when Array
            original_sources.each do |source|
              case source
              when Hash then sources << source
              else return original_sources
              end
            end
          else
            return original_sources
          end
          current_sources.each do |source|
            name = source["name"]
            next unless name.is_a?(String) && referenced_indexes.include?(name)

            existing_index = sources.index do |existing|
              existing["name"] == name || existing["url"] == source["url"]
            end
            existing_index ? sources[existing_index] = source : sources << source
          end
          sources
        end

        sig { returns(PyprojectValueParser::ObjectHash) }
        def metadata
          object_value(@data["_meta"], "_meta")
        end

        sig { params(value: Object, field: String).returns(PyprojectValueParser::ObjectHash) }
        def object_value(value, field)
          PyprojectValueParser.object_hash(value, "#{@context} #{field}")
        rescue TypeError => e
          raise Dependabot::DependencyFileNotParseable.new(@context, e.message)
        end

        sig { params(group: String).returns(T.nilable(PyprojectValueParser::ObjectHash)) }
        def section(group)
          value = @data[group]
          return unless value.is_a?(Hash)

          PyprojectValueParser.object_hash(value, "#{@context} #{group}")
        end
      end
    end
  end
end
