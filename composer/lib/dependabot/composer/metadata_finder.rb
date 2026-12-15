# typed: strong
# frozen_string_literal: true

require "excon"
require "json"
require "sorbet-runtime"

require "dependabot/metadata_finders"
require "dependabot/metadata_finders/base"
require "dependabot/registry_client"
require "dependabot/composer/document_value_parser"
require "dependabot/composer/version"

module Dependabot
  module Composer
    class MetadataFinder < Dependabot::MetadataFinders::Base
      extend T::Sig

      private

      sig { override.returns(T.nilable(Source)) }
      def look_up_source
        source_from_dependency || look_up_source_from_packagist
      end

      sig { returns(T.nilable(Source)) }
      def source_from_dependency
        Source.from_url(dependency.source_string("url"))
      end

      sig { returns(T.nilable(Source)) }
      def look_up_source_from_packagist
        response = Dependabot::RegistryClient.get(url: "https://repo.packagist.org/p2/#{dependency.name.downcase}.json")
        return nil unless response.status == 200

        source_from_packagist_listing(
          T.cast(JSON.parse(response.body), Object),
          "Packagist package '#{dependency.name.downcase}'"
        )
      end

      sig { params(value: Object, context: String).returns(T.nilable(Source)) }
      def source_from_packagist_listing(value, context)
        return if value.nil?

        listing = DocumentValueParser.object_hash(value, context)
        packages = listing["packages"]
        return if packages.nil? || packages == []

        details = DocumentValueParser.object_hash(packages, "#{context} packages")
        versions = details[dependency.name.downcase]
        return unless versions
        return if versions == {}

        raise TypeError, "#{context} versions must be an array" unless versions.is_a?(Array)

        # Packagist returns an array of version listings sorted newest to oldest.
        # So iterate until we find the first URL that appears to be a source URL.
        #
        # NOTE: Each listing may not have all fields because they are minified to remove duplicate elements:
        # * https://github.com/composer/composer/blob/main/UPGRADE-2.0.md#for-composer-repository-implementors
        # * https://github.com/composer/metadata-minifier
        versions.each_with_index do |entry, index|
          source = source_from_version_listing(T.cast(entry, Object), "#{context} versions[#{index}]")
          return source if source
        end
        nil
      end

      sig { params(value: Object, context: String).returns(T.nilable(Source)) }
      def source_from_version_listing(value, context)
        fields = DocumentValueParser.object_hash(value, context)
        source = fields["source"]
        source_url = source.nil? ? nil : DocumentValueParser.object_hash(source, "#{context} source")["url"]
        homepage = DocumentValueParser.optional_string(fields["homepage"], "#{context} homepage")

        Source.from_url(homepage) ||
          Source.from_url(DocumentValueParser.optional_string(source_url, "#{context} source.url"))
      end
    end
  end
end

Dependabot::MetadataFinders
  .register("composer", Dependabot::Composer::MetadataFinder)
