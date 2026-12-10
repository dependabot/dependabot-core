# typed: strict
# frozen_string_literal: true

require "excon"
require "sorbet-runtime"
require "time"

require "dependabot/metadata_finders"
require "dependabot/metadata_finders/base"
require "dependabot/registry_client"
require "dependabot/bun/package/registry_finder"
require "dependabot/bun/version"

module Dependabot
  module Bun
    class MetadataFinder < Dependabot::MetadataFinders::Base
      extend T::Sig

      # RFC 3986 unreserved; others need encoding (explicit ASCII class avoids UTF-8 \w issues)
      CHARS_REQUIRING_ENCODING = /[^A-Za-z0-9._~-]/
      private_constant :CHARS_REQUIRING_ENCODING

      sig { override.returns(T.nilable(String)) }
      def homepage_url
        # Attempt to use version_listing first, as fetching the entire listing
        # array can be slow (if it's large)
        return latest_version_listing["homepage"] if latest_version_listing["homepage"]

        listing = all_version_listings.find { |_, l| l["homepage"] }
        listing&.last&.fetch("homepage", nil) || super
      end

      sig { override.returns(T.nilable(String)) }
      def maintainer_changes
        releaser = npm_releaser
        return unless releaser
        return unless npm_listing.dig("time", dependency.version)
        return if previous_releasers&.include?(releaser)

        encoded_releaser = encode_npm_releaser(releaser)
        "This version was pushed to npm by " \
          "[#{releaser}](https://www.npmjs.com/~#{encoded_releaser}), a new " \
          "releaser for #{dependency.name} since your current version."
      end

      private

      # Percent-encodes npm releaser names for safe inclusion in npmjs.com profile URLs.
      sig { params(releaser: String).returns(String) }
      def encode_npm_releaser(releaser)
        return releaser unless releaser.match?(CHARS_REQUIRING_ENCODING)

        releaser.gsub(CHARS_REQUIRING_ENCODING) do |char|
          char.bytes.map { |byte| "%#{format('%02X', byte)}" }.join
        end
      end

      sig { override.returns(T.nilable(Dependabot::Source)) }
      def look_up_source
        return find_source_from_registry if new_source.nil?

        case new_source_type
        when "git" then find_source_from_git_url
        when "registry" then find_source_from_registry
        else raise "Unexpected source type: #{new_source_type}"
        end
      end

      sig { override.returns(T::Boolean) }
      def source_from_package_metadata?
        new_source.nil? || new_source_type == "registry"
      end

      sig { returns(T.nilable(Object)) }
      def new_source_type
        new_source&.[](:type) || new_source&.fetch("type")
      end

      sig { returns(T.nilable(String)) }
      def npm_releaser
        all_version_listings
          .find { |v, _| v == dependency.version }
          &.last&.dig("_npmUser", "name")
      end

      sig { returns(T.nilable(T::Array[String])) }
      def previous_releasers
        times = npm_listing.fetch("time")

        cutoff =
          if dependency.previous_version && times[dependency.previous_version]
            Time.parse(times[dependency.previous_version])
          elsif times[dependency.version]
            Time.parse(times[dependency.version]) - 1
          end
        return unless cutoff

        all_version_listings
          .reject { |v, _| Time.parse(times[v]) > cutoff }
          .filter_map { |_, d| d.dig("_npmUser", "name") }
      end

      sig { returns(T.nilable(Source)) }
      def find_source_from_registry
        # Attempt to use version_listing first, as fetching the entire listing
        # array can be slow (if it's large)
        potential_sources =
          [
            get_source(latest_version_listing["repository"]),
            get_source(latest_version_listing["homepage"]),
            get_source(latest_version_listing["bugs"])
          ].compact

        return potential_sources.first if potential_sources.any?

        potential_sources =
          all_version_listings.flat_map do |_, listing|
            [
              get_source(listing["repository"]),
              get_source(listing["homepage"]),
              get_source(listing["bugs"])
            ]
          end.compact

        potential_sources.first
      end

      sig { returns(T.nilable(Dependabot::DependencyRequirement::ObjectHash)) }
      def new_source
        sources = dependency.requirements
                            .map(&:source_hash).uniq.compact
                            .sort_by { |source| Package::RegistryFinder.central_registry?(T.cast(source[:url], String)) ? 1 : 0 }

        sources.first
      end

      sig { params(details: T.nilable(T.any(String, T::Hash[String, String]))).returns(T.nilable(Source)) }
      def get_source(details)
        potential_url = get_url(details)
        return unless potential_url

        potential_source = Source.from_url(potential_url)
        return unless potential_source

        potential_source.directory = get_directory(details)
        potential_source
      end

      sig do
        params(
          details: T.nilable(T.any(String, T::Array[String], T::Hash[String, String]))
        ).returns(T.nilable(String))
      end
      def get_url(details)
        return unless details

        url =
          case details
          when String then details
          when Hash then details.fetch("url", nil)
          when Array
            # Try to find the first valid URL string, and if not, return the first string (even if it isn't a URL)
            details.find { |d| d.is_a?(String) && d.match?(%r{^[\w.-]+/[\w.-]+$}) } ||
            details.find { |d| d.is_a?(String) }
          end
        return url unless url&.match?(%r{^[\w.-]+/[\w.-]+$})

        "https://github.com/" + url
      end

      sig { params(details: T.nilable(T.any(String, T::Hash[String, String]))).returns(T.nilable(String)) }
      def get_directory(details)
        # Only return a directory if it is explicitly specified
        return unless details.is_a?(Hash)

        details.fetch("directory", nil)
      end

      sig { returns(T.nilable(Source)) }
      def find_source_from_git_url
        url = new_source&.[](:url) || new_source&.fetch("url")
        Source.from_url(T.cast(url, T.nilable(String)))
      end

      sig { returns(T::Hash[String, T.untyped]) }
      def latest_version_listing
        return @latest_version_listing unless @latest_version_listing.nil?

        @latest_version_listing = T.let({}, T.nilable(T::Hash[String, T.untyped]))

        response = Dependabot::RegistryClient.get(
          url: "#{dependency_url}/latest",
          headers: registry_auth_headers
        )
        return T.must(@latest_version_listing) if response.status >= 500

        begin
          # A registry can answer a missing package with a bare JSON string such as "Not Found"
          parsed = JSON.parse(response.body)
          @latest_version_listing = parsed if parsed.is_a?(Hash)
        rescue JSON::ParserError
          raise unless non_standard_registry?
        end

        T.must(@latest_version_listing)
      rescue JSON::ParserError, Excon::Error::Timeout
        T.must(@latest_version_listing)
      end

      sig { returns(T::Array[[String, T::Hash[String, T.untyped]]]) }
      def all_version_listings
        return [] if npm_listing["versions"].nil?

        npm_listing["versions"]
          .reject { |_, details| details["deprecated"] }
          .sort_by { |version, _| Bun::Version.new(version) }
          .reverse
      end

      sig { returns(T::Hash[String, T.untyped]) }
      def npm_listing
        return @npm_listing unless @npm_listing.nil?

        @npm_listing = T.let({}, T.nilable(T::Hash[String, T.untyped]))

        response = Dependabot::RegistryClient.get(url: dependency_url, headers: registry_auth_headers)
        return T.must(@npm_listing) if response.status >= 500

        begin
          parsed = JSON.parse(response.body)
          @npm_listing = parsed if parsed.is_a?(Hash)
        rescue JSON::ParserError
          raise unless non_standard_registry?
        end

        T.must(@npm_listing)
      rescue Excon::Error::Timeout
        T.must(@npm_listing)
      end

      sig { returns(String) }
      def dependency_url
        registry_url =
          if new_source.nil?
            configured_registry_from_credentials || "https://registry.npmjs.org"
          else
            new_source&.fetch(:url)
          end

        # Remove trailing slashes and escape spaces for proper URL formatting
        registry_url = URI::DEFAULT_PARSER.escape(registry_url)&.gsub(%r{/+$}, "")

        # NPM registries expect slashes to be escaped
        escaped_dependency_name = dependency.name.gsub("/", "%2F")
        "#{registry_url}/#{escaped_dependency_name}"
      end

      sig { returns(T.nilable(String)) }
      def configured_registry_from_credentials
        # Look for a credential that replaces the base registry (global registry replacement)
        replaces_base_cred = credentials.find { |cred| cred["type"] == "npm_registry" && cred.replaces_base? }
        return normalize_registry_url(replaces_base_cred["registry"]) if replaces_base_cred

        nil
      end

      sig { params(registry: T.nilable(String)).returns(T.nilable(String)) }
      def normalize_registry_url(registry)
        return nil unless registry
        return registry if registry.start_with?("http")

        "https://#{registry}"
      end

      sig { returns(T::Hash[String, String]) }
      def registry_auth_headers
        return {} unless auth_token

        { "Authorization" => "Bearer #{auth_token}" }
      end

      sig { returns(String) }
      def dependency_registry
        source = new_source
        return "registry.npmjs.org" if source.nil?

        T.cast(source.fetch(:url), String).gsub("https://", "").gsub("http://", "")
      end

      sig { returns(T.nilable(String)) }
      def auth_token
        credentials
          .select { |cred| cred["type"] == "npm_registry" }
          .find { |cred| cred["registry"] == dependency_registry }
          &.fetch("token", nil)
      end

      sig { returns(T::Boolean) }
      def non_standard_registry?
        dependency_registry != "registry.npmjs.org"
      end
    end
  end
end

Dependabot::MetadataFinders
  .register("bun", Dependabot::Bun::MetadataFinder)
