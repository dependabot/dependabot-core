# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "yaml"
require "dependabot/dependency_file"
require "dependabot/logger"

module Dependabot
  module Package
    class YarnRegistryConfig
      extend T::Sig

      sig { params(file: T.nilable(DependencyFile)).returns(T::Hash[Symbol, T.nilable(String)]) }
      def self.registry_and_token(file)
        return {} unless file

        content = file.content
        return {} unless content

        data = T.cast(YAML.safe_load(content, permitted_classes: [Symbol, String]), Object)
        return {} unless data
        raise TypeError, "#{file.path}: root must be a mapping" unless data.is_a?(Hash)

        new(data, file.path).registry_and_token
      rescue Psych::SyntaxError
        Dependabot.logger.error("YAML parsing error in #{T.must(file).path}")
        {}
      end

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
        optional_string(@data["npmRegistryServer"], "npmRegistryServer")
      end

      # Unlike a named package lookup, the helpers take the first available
      # registry and token independently, and only consult scopes without a global registry.
      sig { returns(T::Hash[Symbol, T.nilable(String)]) }
      def registry_and_token
        global = global_registry
        registry = global || first_scoped_string("npmRegistryServer")
        return {} unless registry

        token = optional_string(@data["npmAuthToken"], "npmAuthToken")
        token ||= first_scoped_string("npmAuthToken") unless global
        { registry: registry, auth_token: token }
      end

      sig { params(scope: String).returns(T.nilable(String)) }
      def scoped_registry(scope)
        scopes = mapping(@data["npmScopes"], "npmScopes")
        return unless scopes

        config = mapping(scopes[scope], "npmScopes.#{scope}")
        return unless config

        value = config["npmRegistryServer"]
        return unless value

        optional_string(value, "npmScopes.#{scope}.npmRegistryServer")
      end

      private

      sig { params(key: String).returns(T.nilable(String)) }
      def first_scoped_string(key)
        scopes = mapping(@data["npmScopes"], "npmScopes")
        return unless scopes

        scopes.each do |scope, config|
          next unless config.is_a?(Hash)

          value = T.cast(config[key], Object)
          return optional_string(value, "npmScopes.#{scope}.#{key}") if value
        end
        nil
      end

      sig { params(value: Object, field: String).returns(T.nilable(T::Hash[Object, Object])) }
      def mapping(value, field)
        return if value.nil?
        raise TypeError, "#{@path}: #{field} must be a mapping" unless value.is_a?(Hash)

        value
      end

      sig { params(value: Object, field: String).returns(T.nilable(String)) }
      def optional_string(value, field)
        return if value.nil?
        raise TypeError, "#{@path}: #{field} must be a string" unless value.is_a?(String)

        value
      end
    end
  end
end
