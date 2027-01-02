# typed: strict
# frozen_string_literal: true

require "dependabot/package/yarn_registry_config"
require "dependabot/dependency_file"
require "sorbet-runtime"

module Dependabot
  module Bun
    class RegistryHelper
      extend T::Sig

      # Keys for configurations
      REGISTRY_KEY = "registry"
      AUTH_KEY = "authToken"

      sig do
        params(
          registry_config_files: T::Hash[Symbol, T.nilable(Dependabot::DependencyFile)],
          credentials: T.nilable(T::Array[Dependabot::Credential])
        ).void
      end
      def initialize(registry_config_files, credentials)
        @registry_config_files = registry_config_files
        @credentials = credentials
      end

      private

      sig { returns(T::Hash[Symbol, T.nilable(String)]) }
      def find_registry_and_token
        # Step 1: Check dependabot.yml configuration
        dependabot_config = config_npm_registry_and_token
        return dependabot_config if dependabot_config[:registry]

        # Step 2: Check .npmrc
        npmrc_config = @registry_config_files[:npmrc]
        npmrc_result = parse_registry_from_npmrc_yarnrc(npmrc_config, "=", "npm")

        return npmrc_result if npmrc_result[:registry]

        # Step 3: Check .yarnrc
        yarnrc_config = @registry_config_files[:yarnrc]
        yarnrc_result = parse_registry_from_npmrc_yarnrc(yarnrc_config, " ", "npm")
        return yarnrc_result if yarnrc_result[:registry]

        # Step 4: Check yarnrc.yml
        Dependabot::Package::YarnRegistryConfig.registry_and_token(@registry_config_files[:yarnrc_yml])
      end

      sig { returns(T::Hash[Symbol, T.nilable(String)]) }
      def config_npm_registry_and_token
        registries = {}

        return registries unless @credentials&.any?

        @credentials.each do |cred|
          next unless cred["type"] == "npm_registry" # Skip if not an npm registry
          next unless cred["replaces-base"] # Skip if not a reverse-proxy registry

          # Set the registry if it's not already set
          registries[:registry] ||= cred["registry"]

          # Set the token if it's not already set
          registries[:auth_token] ||= cred["token"]
        end
        registries
      end

      # Find registry and token in .npmrc or .yarnrc file
      sig do
        params(
          file: T.nilable(Dependabot::DependencyFile),
          separator: String
        ).returns(T::Hash[Symbol, T.nilable(String)])
      end
      def parse_npm_from_npm_or_yarn_rc(file, separator = "=")
        parse_registry_from_npmrc_yarnrc(file, separator, "npm")
      end

      # Find registry and token in .npmrc or .yarnrc file
      sig do
        params(
          file: T.nilable(Dependabot::DependencyFile),
          separator: String,
          scope: T.nilable(String)
        ).returns(T::Hash[Symbol, T.nilable(String)])
      end
      def parse_registry_from_npmrc_yarnrc(file, separator = "=", scope = nil)
        content = file&.content
        return { registry: nil, auth_token: nil } unless content

        global_registry = T.let(nil, T.nilable(String))
        scoped_registry = T.let(nil, T.nilable(String))
        auth_token = T.let(nil, T.nilable(String))

        content.split("\n").each do |line|
          # Split using the provided separator
          key, value = line.strip.split(separator, 2)
          next unless key && value

          # Remove surrounding quotes from keys and values
          cleaned_key = key.strip.gsub(/\A["']|["']\z/, "")
          cleaned_value = value.strip.gsub(/\A["']|["']\z/, "")

          case cleaned_key
          when "registry"
            # Case 1: Found a global registry
            global_registry = cleaned_value
          when "_authToken"
            # Case 2: Found an auth token
            auth_token = cleaned_value
          else
            # Handle scoped registry if a scope is provided
            scoped_registry = cleaned_value if scope && cleaned_key == "@#{scope}:registry"
          end
        end

        # Determine the registry to return (global first, fallback to scoped)
        registry = global_registry || scoped_registry

        { registry: registry, auth_token: auth_token }
      end
    end
  end
end
