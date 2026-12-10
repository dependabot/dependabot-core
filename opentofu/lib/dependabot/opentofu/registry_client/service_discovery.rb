# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/opentofu/registry_client"

module Dependabot
  module Opentofu
    class RegistryClient
      class ServiceDiscovery
        extend T::Sig

        sig { params(fields: RegistryResponse::ObjectFields).void }
        def initialize(fields)
          @fields = fields
        end

        sig { params(body: String).returns(ServiceDiscovery) }
        def self.parse(body)
          new(RegistryResponse.object(body, "OpenTofu service discovery response"))
        end

        sig { returns(ServiceDiscovery) }
        def self.empty
          new(T.let({}, RegistryResponse::ObjectFields))
        end

        sig { params(service_key: String).returns(String) }
        def fetch(service_key)
          value = fields.fetch(service_key)
          return value if value.is_a?(String)

          raise TypeError, "OpenTofu service discovery entry #{service_key} must be a string"
        end

        sig { returns(T::Array[String]) }
        def keys
          fields.keys
        end

        private

        sig { returns(RegistryResponse::ObjectFields) }
        attr_reader :fields
      end
      private_constant :ServiceDiscovery
    end
  end
end
