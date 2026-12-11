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
          object_fields(T.cast(JSON.parse(body), Object), context)
        end

        sig { params(body: String).returns(T::Array[Version]) }
        def self.provider_versions(body)
          context = "OpenTofu provider versions response"
          fields = object(body, context)
          versions(fields.fetch("versions"), "#{context} versions")
        end

        sig { params(body: String).returns(T::Array[Version]) }
        def self.module_versions(body)
          context = "OpenTofu module versions response"
          fields = object(body, context)
          modules = fields.fetch("modules")
          raise TypeError, "#{context} modules must be a non-empty array" unless modules.is_a?(Array) && !modules.empty?

          first_module = object_fields(T.cast(modules.first, Object), "#{context} modules[0]")
          versions(first_module.fetch("versions"), "#{context} modules[0].versions")
        end

        sig do
          params(body: String, identifier: String, version: String)
            .returns(T.nilable(T::Hash[String, T::Array[String]]))
        end
        def self.provider_package_hashes(body, identifier, version)
          value = T.cast(JSON.parse(body), Object)
          return nil if value.is_a?(String)

          fields = object_fields(value, "OpenTofu provider package response")
          packages = fields["packages"]
          return nil unless packages.is_a?(Hash)

          object_fields(packages, "OpenTofu provider package response packages")
            .each_with_object(T.let({}, T::Hash[String, T::Array[String]])) do |(platform, raw_info), result|
              next unless raw_info.is_a?(Hash)

              info = object_fields(raw_info, "OpenTofu provider package response packages.#{platform}")
              raw_hashes = info["hashes"]
              hashes = Array(raw_hashes).each_with_index.map do |hash, index|
                unless hash.is_a?(String)
                  raise TypeError,
                        "OpenTofu provider package response packages.#{platform}.hashes[#{index}] must be a string"
                end

                hash
              end
              if hashes.empty?
                Dependabot.logger.debug(
                  "No package hashes for #{identifier} v#{version} on platform #{platform}; " \
                  "registry returned hashes=#{raw_hashes.inspect}"
                )
              end
              result[platform] = hashes
            end
        end

        sig { params(value: Object, context: String).returns(T::Array[Version]) }
        def self.versions(value, context)
          return [] if value == {}

          raise TypeError, "#{context} must be an array" unless value.is_a?(Array)

          value.each_with_index.map do |entry, index|
            location = "#{context}[#{index}]"
            fields = object_fields(T.cast(entry, Object), location)
            version = fields.fetch("version")
            case version
            when String, Integer, NilClass
              Version.new(version)
            else
              raise TypeError, "#{location}.version must be a string, integer, or null"
            end
          end
        end
        private_class_method :versions

        sig { params(value: Object, context: String).returns(ObjectFields) }
        def self.object_fields(value, context)
          raise TypeError, "#{context} must be an object" unless value.is_a?(Hash)

          value.to_h do |raw_key, raw_value|
            key = T.cast(raw_key, Object)
            raise TypeError, "#{context} keys must be strings" unless key.is_a?(String)

            [key, T.cast(raw_value, Object)]
          end
        end
        private_class_method :object_fields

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
