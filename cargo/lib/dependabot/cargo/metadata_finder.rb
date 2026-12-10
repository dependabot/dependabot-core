# typed: strict
# frozen_string_literal: true

require "excon"
require "sorbet-runtime"

require "dependabot/metadata_finders"
require "dependabot/metadata_finders/base"
require "dependabot/registry_client"
require "dependabot/cargo/registry_response"

module Dependabot
  module Cargo
    class MetadataFinder < Dependabot::MetadataFinders::Base
      extend T::Sig

      SOURCE_KEYS = %w(repository homepage documentation).freeze
      CRATES_IO_API = "https://crates.io/api/v1/crates"

      sig { params(dependency: Dependabot::Dependency, credentials: T::Array[Dependabot::Credential]).void }
      def initialize(dependency:, credentials:)
        super
        @crates_listing = T.let(nil, T.nilable(T::Hash[String, T.anything]))
      end

      private

      sig { override.returns(T.nilable(Dependabot::Source)) }
      def look_up_source
        case new_source_type
        when "default" then find_source_from_crates_listing
        when "registry" then find_source_from_crates_listing
        when "git" then find_source_from_git_url
        else raise "Unexpected source type: #{new_source_type}"
        end
      end

      sig { override.returns(T::Boolean) }
      def source_from_package_metadata?
        new_source_type != "git"
      end

      sig { returns(T.nilable(String)) }
      def new_source_type
        dependency.source_type
      end

      sig { returns(T.nilable(Dependabot::Source)) }
      def find_source_from_crates_listing
        potential_source_urls =
          SOURCE_KEYS
          .filter_map do |key|
            crate = T.cast(T.must(crates_listing)["crate"], T.nilable(T::Hash[String, T.anything]))
            T.cast(crate&.fetch(key, nil), T.nilable(String))
          end

        source_url = potential_source_urls.find { |url| Source.from_url(url) }
        Source.from_url(source_url)
      end

      sig { returns(T.nilable(Dependabot::Source)) }
      def find_source_from_git_url
        Source.from_url(dependency.source_string("url", allowed_types: ["git"]))
      end

      sig { returns(T.nilable(T::Hash[String, T.anything])) }
      def crates_listing
        return @crates_listing unless @crates_listing.nil?

        index = dependency.source_string("index") || CRATES_IO_API
        hdrs = build_headers(index, dependency.source_string("name"))

        url = metadata_fetch_url(dependency, index)
        response = Dependabot::RegistryClient.get(url: url, headers: hdrs)
        return @crates_listing = {} if response.status == 404

        RegistryResponse.raise_for_error_status!(response, index.delete_prefix("sparse+")) if index != CRATES_IO_API

        @crates_listing = RegistryResponse.with_parse_error_context(response, url) { parse_response(response, index) }
      end

      sig do
        params(index: String, registry_name: T.nilable(String))
          .returns(T::Hash[String, String])
      end
      def build_headers(index, registry_name)
        hdrs = { "User-Agent" => "Dependabot (dependabot.com)" }
        return hdrs if index == CRATES_IO_API
        return hdrs if registry_name.nil?

        credentials.find { |cred| cred["type"] == "cargo_registry" && cred["registry"] == registry_name }&.tap do |cred|
          hdrs["Authorization"] = "Token #{cred['token']}"
        end

        hdrs
      end

      sig { params(response: Excon::Response, index: String).returns(T::Hash[String, T.anything]) }
      def parse_response(response, index)
        if index.start_with?("sparse+")
          parsed_response = response.body.lines.map { |line| JSON.parse(line) }
          { "versions" => parsed_response }
        else
          JSON.parse(response.body)
        end
      end

      sig { params(dependency: Dependabot::Dependency, index: String).returns(String) }
      def metadata_fetch_url(dependency, index)
        # An empty `include` tells crates.io to skip versions, keywords, categories, badges and
        # download stats, which we don't read and which make up most of the response.
        return "#{index}/#{dependency.name}?include=" if index == CRATES_IO_API

        # Determine cargo's index file path for the dependency
        index = index.delete_prefix("sparse+")
        name_length = dependency.name.length
        dependency_path = case name_length
                          when 1, 2
                            "#{name_length}/#{dependency.name}"
                          when 3
                            "#{name_length}/#{dependency.name[0..1]}/#{dependency.name}"
                          else
                            "#{dependency.name[0..1]}/#{dependency.name[2..3]}/#{dependency.name}"
                          end

        "#{index}#{'/' unless index.end_with?('/')}#{dependency_path}"
      end
    end
  end
end

Dependabot::MetadataFinders.register("cargo", Dependabot::Cargo::MetadataFinder)
