# typed: strong
# frozen_string_literal: true

require "json"
require "sorbet-runtime"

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

        private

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
