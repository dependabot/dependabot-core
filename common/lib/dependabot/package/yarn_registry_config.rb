# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

module Dependabot
  module Package
    class YarnRegistryConfig
      extend T::Sig

      sig { params(data: T::Hash[Object, Object], path: String).void }
      def initialize(data, path)
        @data = data
        @path = path
      end

      sig { returns(T::Boolean) }
      def global_registry_configured?
        @data.key?("npmRegistryServer")
      end

      sig { returns(T.nilable(String)) }
      def global_registry
        server(@data["npmRegistryServer"], "npmRegistryServer")
      end

      sig { params(scope: String).returns(T.nilable(String)) }
      def scoped_registry(scope)
        scopes = mapping(@data["npmScopes"], "npmScopes")
        return unless scopes

        config = mapping(scopes[scope], "npmScopes.#{scope}")
        return unless config

        value = config["npmRegistryServer"]
        return unless value

        server(value, "npmScopes.#{scope}.npmRegistryServer")
      end

      private

      sig { params(value: Object, field: String).returns(T.nilable(T::Hash[Object, Object])) }
      def mapping(value, field)
        return if value.nil?
        raise TypeError, "#{@path}: #{field} must be a mapping" unless value.is_a?(Hash)

        value
      end

      sig { params(value: Object, field: String).returns(T.nilable(String)) }
      def server(value, field)
        return if value.nil?
        raise TypeError, "#{@path}: #{field} must be a string" unless value.is_a?(String)

        value
      end
    end
  end
end
