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
          @data.keys.each do |group|
            next if group == "_meta"

            section_data = section(group)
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

        sig { params(index: String).returns(T.nilable(String)) }
        def source_url_for_index(index)
          fields = case @data["_meta"]
                   when Hash then T.cast(@data["_meta"], PyprojectValueParser::ObjectHash)
                   end
          return unless fields

          sources = case fields["sources"]
                    when Array then T.cast(fields["sources"], T::Array[Object])
                    end
          return unless sources

          source_hashes = sources.filter_map do |entry|
            case entry
            when Hash then entry
            end
          end
          source = source_hashes.find { |entry| T.cast(entry["name"], Object) == index }
          url = T.cast(source&.fetch("url", nil), Object)
          url if url.is_a?(String)
        end

        sig do
          params(
            metadata: PreservedMetadata,
            updated_lockfile: PipfileLockDocument,
            current_sources: T::Array[T::Hash[String, Object]]
          ).returns(PreservedMetadata)
        end
        def metadata_with_updated_sources(metadata:, updated_lockfile:, current_sources:)
          source_document = PipfileDocument.new(data: { "source" => current_sources }, context: "Pipfile")
          sources = reconciled_sources(
            original_sources: metadata.sources,
            current_sources: current_sources,
            updated_lockfile: updated_lockfile,
            source_document: source_document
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
            updated_lockfile: PipfileLockDocument,
            source_document: PipfileDocument
          ).returns(Object)
        end
        def reconciled_sources(original_sources:, current_sources:, updated_lockfile:, source_document:)
          sources = copy_original_sources(original_sources)
          return original_sources unless sources

          referenced_indexes = updated_lockfile.dependency_indexes
          current_source_names = current_sources.filter_map do |source|
            name = source["name"]
            name if name.is_a?(String)
          end
          protected_source_names = current_source_names | referenced_indexes
          current_sources.each do |source|
            name = source["name"]
            next unless name.is_a?(String) && referenced_indexes.include?(name)

            replace_source(sources, source, name, protected_source_names, source_document)
          end
          add_generated_sources(
            sources: sources,
            current_sources: current_sources,
            indexes: referenced_indexes - current_source_names,
            protected_source_names: protected_source_names,
            updated_lockfile: updated_lockfile,
            source_document: source_document
          )
          sources
        end

        sig do
          params(
            sources: T::Array[T::Hash[String, Object]],
            current_sources: T::Array[T::Hash[String, Object]],
            indexes: T::Array[String],
            protected_source_names: T::Array[String],
            updated_lockfile: PipfileLockDocument,
            source_document: PipfileDocument
          ).void
        end
        def add_generated_sources(
          sources:,
          current_sources:,
          indexes:,
          protected_source_names:,
          updated_lockfile:,
          source_document:
        )
          indexes.each do |index|
            url = updated_lockfile.source_url_for_index(index)
            next unless url

            safe_url = source_url_without_userinfo(url)
            source = current_sources.find { |current_source| current_source["url"] == url }
            source ||= current_sources.find do |current_source|
              current_url = current_source["url"]
              current_url.is_a?(String) &&
                source_document.source_urls_match?(source_url_without_userinfo(current_url), safe_url)
            end
            next unless source

            replace_source(
              sources,
              source.merge("name" => index),
              index,
              protected_source_names,
              source_document
            )
          end
        end

        sig { params(url: String).returns(String) }
        def source_url_without_userinfo(url)
          parts = url.split("://", 2)
          return url unless parts.length == 2

          scheme = parts.fetch(0)
          remainder = parts.fetch(1)
          authority = remainder.split(%r{[/?#]}, 2).first
          return url unless authority

          _userinfo, separator, host = authority.rpartition("@")
          return url if separator.empty?

          "#{scheme}://#{host}#{remainder.delete_prefix(authority)}"
        end

        sig { params(original_sources: Object).returns(T.nilable(T::Array[T::Hash[String, Object]])) }
        def copy_original_sources(original_sources)
          return [] if original_sources.nil?
          return unless original_sources.is_a?(Array)

          sources = original_sources.filter_map do |source|
            case source
            when Hash then source
            end
          end
          return unless sources.length == original_sources.length

          sources
        end

        sig do
          params(
            sources: T::Array[T::Hash[String, Object]],
            source: T::Hash[String, Object],
            name: String,
            protected_source_names: T::Array[String],
            source_document: PipfileDocument
          ).void
        end
        def replace_source(sources, source, name, protected_source_names, source_document)
          index = sources.index { |existing| existing["name"] == name }
          index ||= fallback_source_index(sources, source, protected_source_names, source_document)
          if index
            existing_source = sources.fetch(index)
            updated_source = existing_source.merge(source)
            unless source_urls_match?(existing_source, source, source_document) || source.key?("verify_ssl")
              updated_source["verify_ssl"] = default_verify_ssl?(source["url"])
            end
            sources[index] = updated_source
          else
            sources << if source.key?("verify_ssl")
                         source
                       else
                         source.merge("verify_ssl" => default_verify_ssl?(source["url"]))
                       end
          end
        end

        sig { params(url: Object).returns(T::Boolean) }
        def default_verify_ssl?(url)
          url.is_a?(String) && url.match?(%r{\Ahttps://}i)
        end

        sig do
          params(
            sources: T::Array[T::Hash[String, Object]],
            source: T::Hash[String, Object],
            protected_source_names: T::Array[String],
            source_document: PipfileDocument
          ).returns(T.nilable(Integer))
        end
        def fallback_source_index(sources, source, protected_source_names, source_document)
          exact_index = sources.index do |existing|
            available_legacy_source?(existing, protected_source_names) &&
              source["url"].is_a?(String) && existing["url"] == source["url"]
          end
          exact_index || sources.index do |existing|
            available_legacy_source?(existing, protected_source_names) &&
              source_urls_match?(existing, source, source_document)
          end
        end

        sig do
          params(source: T::Hash[String, Object], protected_source_names: T::Array[String]).returns(T::Boolean)
        end
        def available_legacy_source?(source, protected_source_names)
          name = source["name"]
          !name.is_a?(String) || !protected_source_names.include?(name)
        end

        sig do
          params(
            existing: T::Hash[String, Object],
            updated: T::Hash[String, Object],
            source_document: PipfileDocument
          ).returns(T::Boolean)
        end
        def source_urls_match?(existing, updated, source_document)
          old_url = existing["url"]
          new_url = updated["url"]
          return false unless old_url.is_a?(String) && new_url.is_a?(String)

          source_document.source_urls_match?(
            source_url_without_userinfo(old_url),
            source_url_without_userinfo(new_url)
          )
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
