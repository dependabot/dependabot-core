# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/opentofu/registry_client"

module Dependabot
  module Opentofu
    class RegistryClient
      class CachedOciToken < T::ImmutableStruct
        extend T::Sig

        const :token, String
        const :expires_at, Float

        sig { params(fields: T::Hash[String, Object]).returns(T.nilable(CachedOciToken)) }
        def self.from_fields(fields)
          token = fields["token"]
          return nil if token.nil?

          raise TypeError, "OCI token response token must be a string" unless token.is_a?(String)

          lifetime = lifetime_in_seconds(fields.fetch("expires_in", 60))
          new(token: token, expires_at: Time.now.to_f + lifetime - 10)
        end

        sig { params(value: Object).returns(Integer) }
        def self.lifetime_in_seconds(value)
          case value
          when String, Integer, Float, NilClass
            value.to_i
          else
            raise TypeError, "OCI token response expires_in must support integer conversion"
          end
        end
        private_class_method :lifetime_in_seconds
      end
      private_constant :CachedOciToken
    end
  end
end
