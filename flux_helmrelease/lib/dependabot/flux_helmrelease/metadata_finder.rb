# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/metadata_finders"
require "dependabot/metadata_finders/base"
require "dependabot/source"
require "dependabot/flux_helmrelease/package/package_details_fetcher"

module Dependabot
  module FluxHelmrelease
    class MetadataFinder < Dependabot::MetadataFinders::Base
      extend T::Sig

      private

      # Charts list their source code repositories under `sources` (and
      # sometimes `home`) in Chart.yaml, which index.yaml and the manifest
      # annotations of OCI charts include.
      sig { override.returns(T.nilable(Dependabot::Source)) }
      def look_up_source
        fetcher = Package::PackageDetailsFetcher.new(dependency: dependency, credentials: credentials)
        url = fetcher.source_code_url(dependency.version.to_s)
        url ? Dependabot::Source.from_url(url) : nil
      rescue StandardError => e
        Dependabot.logger.warn("Error looking up source for chart #{dependency.name}: #{e.message}")
        nil
      end
    end
  end
end

Dependabot::MetadataFinders.register("flux_helmrelease", Dependabot::FluxHelmrelease::MetadataFinder)
