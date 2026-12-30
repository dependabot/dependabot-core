# typed: strong
# frozen_string_literal: true

require "excon"

require "dependabot/bundler/update_checker"
require "dependabot/update_checkers/version_filters"
require "dependabot/bundler/requirement"
require "dependabot/shared_helpers"
require "dependabot/errors"
require "dependabot/package/package_latest_version_finder"
require "dependabot/bundler/update_checker/latest_version_finder/" \
        "dependency_source"
require "dependabot/bundler/package/package_details_fetcher"
require "sorbet-runtime"

module Dependabot
  module Bundler
    class UpdateChecker
      class LatestVersionFinder < Dependabot::Package::PackageLatestVersionFinder
        extend T::Sig

        sig do
          params(
            dependency: Dependabot::Dependency,
            dependency_files: T::Array[Dependabot::DependencyFile],
            credentials: T::Array[Dependabot::Credential],
            ignored_versions: T::Array[String],
            security_advisories: T::Array[Dependabot::SecurityAdvisory],
            cooldown_options: T.nilable(Dependabot::Package::ReleaseCooldownOptions),
            raise_on_ignored: T::Boolean,
            options: T::Hash[Symbol, T.untyped]
          ).void
        end
        def initialize(
          dependency:,
          dependency_files:,
          credentials:,
          ignored_versions:,
          security_advisories:,
          cooldown_options: nil,
          raise_on_ignored: false,
          options: {}
        )
          @package_details = T.let(nil, T.nilable(Dependabot::Package::PackageDetails))
          fetcher = Package::PackageDetailsFetcher.new(
            dependency: dependency,
            dependency_files: dependency_files,
            credentials: credentials
          )
          @package_details_fetcher = T.let(fetcher, Package::PackageDetailsFetcher)
          @latest_version_details = T.let(nil, T.nilable(VersionDetails))
          @releases_from_dependency_source = T.let(nil, T.nilable(T::Array[Dependabot::Package::PackageRelease]))
          super
        end

        sig { override.returns(T.nilable(Dependabot::Package::PackageDetails)) }
        def package_details
          @package_details ||= @package_details_fetcher.fetch
        end

        sig { returns(T.nilable(VersionDetails)) }
        def latest_version_details
          @latest_version_details ||= begin
            latest_version = fetch_latest_version(language_version: nil)
            if latest_version
              raise TypeError, "expected a Bundler version" unless latest_version.is_a?(Dependabot::Bundler::Version)

              VersionDetails.new(version: latest_version)
            end
          end
        end

        sig { override.returns(T::Boolean) }
        def cooldown_enabled?
          true
        end

        sig { override.returns(T.nilable(T::Array[Dependabot::Package::PackageRelease])) }
        def available_versions
          releases = package_details&.releases
          return nil if releases.nil?
          return releases if @package_details_fetcher.versions_api_registry == "https://rubygems.org" &&
                             dependency_source.public_rubygems?

          source_versions = releases_from_dependency_source
          return [] if source_versions.empty?

          # Some private registries don't support the versions API that we use for fetching release dates for cooldown.
          # In that case, skip cooldown and just return all versions.
          return source_versions if releases.empty?

          releases.select do |release|
            source_versions.any? { |v| v.to_s == release.version.to_s }
          end
        end

        private

        sig do
          params(language_version: T.nilable(T.any(String, Dependabot::Version)))
            .returns(T.nilable(Dependabot::Version))
        end
        def fetch_lowest_security_fix_version(language_version: nil) # rubocop:disable Lint/UnusedMethodArgument
          return if dependency_source.git?

          relevant_versions = releases_from_dependency_source
          relevant_versions = filter_prerelease_versions(relevant_versions)
          relevant_versions = Dependabot::UpdateCheckers::VersionFilters
                              .filter_vulnerable_versions(
                                relevant_versions,
                                security_advisories
                              )
          relevant_versions = filter_ignored_versions(relevant_versions)
          relevant_versions = filter_lower_versions(relevant_versions)

          relevant_versions.min_by(&:version)&.version
        end

        sig { returns(T::Array[Dependabot::Package::PackageRelease]) }
        def releases_from_dependency_source
          return @releases_from_dependency_source if @releases_from_dependency_source

          @releases_from_dependency_source =
            dependency_source.versions.map do |version|
              Dependabot::Package::PackageRelease.new(
                version: version
              )
            end
          @releases_from_dependency_source
        end

        sig { returns(T::Boolean) }
        def wants_prerelease?
          @wants_prerelease ||= T.let(
            begin
              current_version = dependency.numeric_version
              current_version&.prerelease? || dependency.requirements.any? do |req|
                T.must(req.requirement_string).match?(/[a-z]/i)
              end
            end,
            T.nilable(T::Boolean)
          )
        end

        sig { returns(DependencySource) }
        def dependency_source
          @dependency_source ||= T.let(
            DependencySource.new(
              dependency: dependency,
              dependency_files: dependency_files,
              credentials: credentials,
              options: options
            ),
            T.nilable(DependencySource)
          )
        end
      end
    end
  end
end
