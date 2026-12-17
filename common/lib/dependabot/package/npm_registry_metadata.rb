# typed: strong
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "dependabot/source"

module Dependabot
  module Package
    class NpmRegistryMetadata
      extend T::Sig

      SHORTHAND = %r{^[\w.-]+/[\w.-]+$}

      sig { params(body: String).returns(NpmRegistryMetadata) }
      def self.from_json(body)
        data = T.cast(JSON.parse(body), Object)
        data.is_a?(Hash) ? new(data) : new
      end

      sig { params(data: T::Hash[String, Object]).void }
      def initialize(data = {})
        @data = data
      end

      sig { returns(T.nilable(String)) }
      def repository_url
        link_url("repository")
      end

      sig { params(seen_urls: T.nilable(T::Set[String])).returns(T.nilable(Dependabot::Source)) }
      def source(seen_urls = nil)
        %w(repository homepage bugs).each do |field|
          url = link_url(field)
          next unless url
          next if seen_urls && !seen_urls.add?(url)

          candidate = Dependabot::Source.from_url(url)
          next unless candidate

          details = @data[field]
          # A link to a README does not imply that the package lives in its directory.
          directory = T.cast(details["directory"], Object) if details.is_a?(Hash)
          candidate.directory = optional_string(directory, "#{field}.directory")
          return candidate
        end
        nil
      end

      sig { returns(T.nilable(String)) }
      def homepage
        value = @data["homepage"]
        optional_string(value, "homepage") if value
      end

      sig { returns(T::Array[[String, NpmRegistryMetadata]]) }
      def versions
        entries = object("versions")
        return [] unless entries

        entries.filter_map do |version, details|
          raise TypeError, "versions.#{version} must be an object" unless details.is_a?(Hash)
          next if T.cast(details["deprecated"], Object)

          [version, NpmRegistryMetadata.new(details)]
        end
      end

      sig { returns(T.nilable(String)) }
      def releaser
        optional_string(object("_npmUser")&.[]("name"), "_npmUser.name")
      end

      sig { params(version: T.nilable(String)).returns(T.nilable(String)) }
      def timestamp(version)
        return unless version

        optional_string(object("time")&.[](version), "time.#{version}")
      end

      sig { params(names: T::Array[String]).returns(T::Hash[String, String]) }
      def scripts(names)
        result = T.let({}, T::Hash[String, String])
        return result unless @data["scripts"]

        scripts = T.must(object("scripts"))
        names.each do |name|
          next unless scripts.key?(name)

          command = scripts[name]
          raise TypeError, "scripts.#{name} must be a string" unless command.is_a?(String)

          result[name] = command
        end
        result
      end

      sig { returns(T::Boolean) }
      def attested?
        object("dist")&.[]("attestations").is_a?(Hash)
      end

      private

      sig { params(field: String).returns(T.nilable(String)) }
      def link_url(field)
        details = @data[field]
        url = case details
              when nil then return
              when String then details
              when Hash then optional_string(T.cast(details["url"], Object), "#{field}.url")
              when Array
                strings = details.grep(String)
                strings.find { |item| item.match?(SHORTHAND) } || strings.first
              else raise TypeError, "#{field} must be a string, object or array"
              end
        return url unless url&.match?(SHORTHAND)

        "https://github.com/#{url}"
      end

      sig { params(field: String).returns(T.nilable(T::Hash[String, Object])) }
      def object(field)
        value = @data[field]
        return if value.nil?
        raise TypeError, "#{field} must be an object" unless value.is_a?(Hash)

        value
      end

      sig { params(value: Object, field: String).returns(T.nilable(String)) }
      def optional_string(value, field)
        return if value.nil?
        raise TypeError, "#{field} must be a string" unless value.is_a?(String)

        value
      end
    end
  end
end
