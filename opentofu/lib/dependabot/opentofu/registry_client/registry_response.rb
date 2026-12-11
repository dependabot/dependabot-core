# typed: strong
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "dependabot/opentofu/registry_client"

module Dependabot
  module Opentofu
    class RegistryClient
      module RegistryResponse
        extend T::Sig

        ObjectFields = T.type_alias { T::Hash[String, Object] }
        TagValue = T.type_alias { T.nilable(T.any(String, Integer)) }

        sig { params(body: String, context: String).returns(ObjectFields) }
        def self.object(body, context)
          value = T.cast(JSON.parse(body), Object)
          raise TypeError, "#{context} must be an object" unless value.is_a?(Hash)

          value.to_h do |raw_key, raw_value|
            key = T.cast(raw_key, Object)
            raise TypeError, "#{context} keys must be strings" unless key.is_a?(String)

            [key, T.cast(raw_value, Object)]
          end
        end

        sig { params(body: String).returns(T::Array[TagValue]) }
        def self.tags(body)
          fields = object(body, "OCI tag response")
          Array(fields["tags"]).each_with_index.map do |entry, index|
            case entry
            when String, Integer, NilClass
              entry
            else
              raise TypeError, "OCI tag response tags[#{index}] must be a string, integer, or null"
            end
          end
        end
      end
      private_constant :RegistryResponse
    end
  end
end
