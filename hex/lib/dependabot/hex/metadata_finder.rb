# typed: strong
# frozen_string_literal: true

require "excon"
require "dependabot/metadata_finders"
require "dependabot/metadata_finders/base"
require "dependabot/registry_client"
require "dependabot/hex/package/registry_document"
require "sorbet-runtime"

module Dependabot
  module Hex
    class MetadataFinder < Dependabot::MetadataFinders::Base
      extend T::Sig

      private

      sig { override.returns(T.nilable(Dependabot::Source)) }
      def look_up_source
        case new_source_type
        when "default" then find_source_from_hex_listing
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
      def find_source_from_hex_listing
        response = Dependabot::RegistryClient.get(
          url: "https://hex.pm/api/packages/#{dependency.metadata[:hex_package] || dependency.name}"
        )
        document = Package::RegistryDocument.from_json(response.body, package_name: dependency.name)
        document.each_source_url do |url|
          source = Source.from_url(url)
          return source if source
        end

        nil
      end

      sig { returns(T.nilable(Dependabot::Source)) }
      def find_source_from_git_url
        Source.from_url(dependency.source_string("url", allowed_types: ["git"]))
      end
    end
  end
end

Dependabot::MetadataFinders.register("hex", Dependabot::Hex::MetadataFinder)
