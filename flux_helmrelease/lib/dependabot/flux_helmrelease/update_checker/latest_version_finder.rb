# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/package/package_latest_version_finder"
require "dependabot/update_checkers/base"
require "dependabot/update_checkers/cooldown_calculation"
require "dependabot/flux_helmrelease/package/package_details_fetcher"

module Dependabot
  module FluxHelmrelease
    class UpdateChecker < Dependabot::UpdateCheckers::Base
      # Cooldown is applied using the `created` timestamp that index.yaml
      # records for every chart version, or for OCI charts the
      # `org.opencontainers.image.created` annotation of the chart's manifest.
      class LatestVersionFinder < Dependabot::Package::PackageLatestVersionFinder
        extend T::Sig

        # Versions older than the current one can never be updated to, so we
        # drop them up front. Otherwise, when every newer version is in the
        # cooldown, an old release outside of it would be picked as the latest
        # version rather than falling back to the current one.
        sig { override.returns(T.nilable(Dependabot::Package::PackageDetails)) }
        def package_details
          @package_details ||= begin
            details = package_details_fetcher.fetch
            current_version = dependency.numeric_version
            releases = details.releases.reject { |release| current_version && release.version < current_version }

            Dependabot::Package::PackageDetails.new(dependency: dependency, releases: releases)
          end
        end

        private

        sig { returns(Package::PackageDetailsFetcher) }
        def package_details_fetcher
          @package_details_fetcher ||= T.let(
            Package::PackageDetailsFetcher.new(dependency: dependency, credentials: credentials),
            T.nilable(Package::PackageDetailsFetcher)
          )
        end

        # Looking up the date of an OCI chart version takes a request per
        # version, so only do it for versions we could actually update to.
        #
        # OCI releases are listed newest first, so once we've found a version
        # outside its cooldown, older versions can never be picked over it and
        # we skip their lookups.
        sig { override.params(release: Dependabot::Package::PackageRelease).returns(T.nilable(Time)) }
        def released_at_for(release)
          return release.released_at if release.released_at
          return unless candidate_for_update?(release)

          released_at = release_dates.fetch(release.version.to_s) do
            release_dates[release.version.to_s] = package_details_fetcher.released_at(release)
          end
          @newest_outside_cooldown = T.let(release.version, T.nilable(Dependabot::Version)) unless
            released_at && in_cooldown_window?(release, released_at)

          released_at
        end

        sig { params(release: Dependabot::Package::PackageRelease).returns(T::Boolean) }
        def candidate_for_update?(release)
          newest_outside_cooldown = @newest_outside_cooldown
          return false if newest_outside_cooldown && release.version < newest_outside_cooldown

          current_version = dependency.numeric_version
          return false if current_version && release.version <= current_version
          return false if release.version.prerelease? && !wants_prerelease?

          ignore_requirements.none? { |requirement| requirement.satisfied_by?(release.version) }
        end

        sig { params(release: Dependabot::Package::PackageRelease, released_at: Time).returns(T::Boolean) }
        def in_cooldown_window?(release, released_at)
          current_version = dependency.numeric_version
          days = cooldown_days_for(current_version, release.version)
          Dependabot::UpdateCheckers::CooldownCalculation.within_cooldown_window?(released_at, days)
        end

        sig { returns(T::Hash[String, T.nilable(Time)]) }
        def release_dates
          @release_dates ||= T.let({}, T.nilable(T::Hash[String, T.nilable(Time)]))
        end
      end
    end
  end
end
