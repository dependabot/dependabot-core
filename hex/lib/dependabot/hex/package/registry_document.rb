# typed: strong
# frozen_string_literal: true

require "json"
require "time"
require "sorbet-runtime"
require "dependabot/hex/version"
require "dependabot/package/package_release"

module Dependabot
  module Hex
    module Package
      class RegistryDocument
        extend T::Sig

        ObjectHash = T.type_alias { T::Hash[String, Object] }
        SOURCE_KEYS = %w(
          GitHub Github github
          GitLab Gitlab gitlab
          BitBucket Bitbucket bitbucket
          Source source
        ).freeze
        private_constant :ObjectHash, :SOURCE_KEYS

        sig { params(content: String, package_name: String).returns(RegistryDocument) }
        def self.from_json(content, package_name:)
          new(T.cast(JSON.parse(content), Object), package_name)
        end

        sig { params(data: Object, package_name: String).void }
        def initialize(data, package_name)
          @data = data
          @context = T.let("Hex package '#{package_name}'", String)
        end

        sig { params(_block: T.proc.params(url: String).void).void }
        def each_source_url(&_block)
          fields = object_hash(@data, @context)
          meta = fields["meta"]
          return if meta.nil?

          links = object_hash(meta, "#{@context} meta")["links"]
          return if links.nil?

          values = object_hash(links, "#{@context} meta.links")
          SOURCE_KEYS.each do |key|
            value = values[key]
            next if value.nil? || value == false

            yield string_value(value, "#{@context} meta.links.#{key}")
          end
        end

        sig { params(_block: T.proc.params(release: Dependabot::Package::PackageRelease).void).void }
        def each_release(&_block)
          return if @data.nil?

          fields = object_hash(@data, @context)
          releases = fields.fetch("releases", [])
          return if releases.nil? || releases == false || releases == {}

          raise TypeError, "#{@context} releases must be an array" unless releases.is_a?(Array)

          releases.each_with_index do |entry, index|
            yield release_from(T.cast(entry, Object), "#{@context} releases[#{index}]")
          end
        end

        private

        sig { params(value: Object, context: String).returns(Dependabot::Package::PackageRelease) }
        def release_from(value, context)
          fields = object_hash(value, context)
          Dependabot::Package::PackageRelease.new(
            version: release_version(fields["version"], "#{context}.version"),
            released_at: release_time(fields["inserted_at"], "#{context}.inserted_at"),
            url: optional_string_value(fields["url"], "#{context}.url")
          )
        end

        sig { params(value: Object, context: String).returns(Dependabot::Version) }
        def release_version(value, context)
          return Hex::Version.new(value) if value.nil? || value.is_a?(String) || value.is_a?(Integer)

          raise TypeError, "#{context} must be a string or integer"
        end

        sig { params(value: Object, context: String).returns(T.nilable(Time)) }
        def release_time(value, context)
          return if value.nil? || value == false

          case value
          when String, Integer, Float then Time.new(value)
          else raise TypeError, "#{context} must be a timestamp string or numeric year"
          end
        end

        sig { params(value: Object, context: String).returns(T.nilable(String)) }
        def optional_string_value(value, context)
          return if value.nil?

          string_value(value, context)
        end

        sig { params(value: Object, context: String).returns(ObjectHash) }
        def object_hash(value, context)
          raise TypeError, "#{context} must be an object" unless value.is_a?(Hash)

          value.to_h do |raw_key, raw_value|
            key = T.cast(raw_key, Object)
            raise TypeError, "#{context} keys must be strings" unless key.is_a?(String)

            [key, T.cast(raw_value, Object)]
          end
        end

        sig { params(value: Object, context: String).returns(String) }
        def string_value(value, context)
          return value if value.is_a?(String)

          raise TypeError, "#{context} must be a string"
        end
      end
    end
  end
end
