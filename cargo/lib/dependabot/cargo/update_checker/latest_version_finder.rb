# typed: strong
# frozen_string_literal: true

require "excon"
require "dependabot/cargo/update_checker"
require "dependabot/update_checkers/version_filters"
require "dependabot/registry_client"
require "dependabot/cargo/package/package_details_fetcher"
require "dependabot/package/package_latest_version_finder"
require "sorbet-runtime"
require "toml-rb"

module Dependabot
  module Cargo
    class UpdateChecker
      class LatestVersionFinder < Dependabot::Package::PackageLatestVersionFinder
        extend T::Sig

        CRATES_IO_LOCKFILE_SOURCE = "registry+https://github.com/rust-lang/crates.io-index"

        sig do
          override.returns(T.nilable(Dependabot::Package::PackageDetails))
        end
        def package_details
          @package_details ||= Package::PackageDetailsFetcher.new(
            dependency: dependency,
            dependency_files: dependency_files,
            credentials: credentials
          ).fetch
        end

        sig do
          override.params(language_version: T.nilable(T.any(String, Dependabot::Version)))
                  .returns(T.nilable(Dependabot::Version))
        end
        def latest_version(language_version: nil)
          @latest_version ||= fetch_latest_version(language_version: language_version)

          # Grouping reads this after preflight. Refresh it even on a cache hit
          # because another checker can apply a different cooldown to the same dependency.
          unless dependency.top_level?
            dependency.metadata[:cargo_upgrades_excluded_by_cooldown] = any_upgrades_excluded_by_cooldown?
          end

          @latest_version
        end

        sig do
          override.params(language_version: T.nilable(T.any(String, Dependabot::Version)))
                  .returns(T.nilable(Dependabot::Version))
        end
        def lowest_security_fix_version(language_version: nil)
          @lowest_security_fix_version ||= fetch_lowest_security_fix_version(language_version: language_version)
        end

        # Compare Cargo's selected release with the cooldown for this locked version, not with the
        # latest permitted version: a newer release may be permitted but outside Cargo's constraints.
        sig { params(locked_source: String, selected_version: Gem::Version).returns(T::Boolean) }
        def cooling_down?(locked_source:, selected_version:)
          return false unless cooldown_options && can_use_crates_io_metadata?(locked_source)

          release = available_versions&.find { |entry| entry.version.to_s == selected_version.to_s }
          !release.nil? && in_cooldown_period?(release)
        end

        # Returns eligible versions between the locked version and Cargo's excluded selection, newest first.
        # If the locked source cannot be matched to the release metadata, returns no candidates.
        # Cargo still needs to verify any candidates.
        sig { params(locked_source: String, excluded_version: Gem::Version).returns(T::Array[Dependabot::Version]) }
        def fallback_candidates(locked_source:, excluded_version:)
          locked_version = dependency.numeric_version
          return [] unless locked_version && locked_version < excluded_version
          return [] unless can_use_crates_io_metadata?(locked_source)

          releases = releases_eligible_for_latest_selection || []
          candidates = releases.select do |release|
            release.version > locked_version && release.version < excluded_version
          end
          candidates_without_known_advisories = Dependabot::UpdateCheckers::VersionFilters.filter_vulnerable_versions(
            candidates, security_advisories
          )
          candidates_without_known_advisories.map(&:version).uniq.sort.reverse
        end

        protected

        # Only transitive fallback selection can reuse the releases filtered
        # during preflight, and only with the same filtering criteria.
        sig do
          override.params(
            language_version: T.nilable(T.any(String, Dependabot::Version)),
            enforce_requirements: T::Boolean
          ).returns(T.nilable(T::Array[Dependabot::Package::PackageRelease]))
        end
        def releases_eligible_for_latest_selection(language_version: nil, enforce_requirements: false)
          return super if language_version || enforce_requirements || dependency.top_level?

          @releases_eligible_for_latest_selection ||= T.let(
            super, T.nilable(T::Array[Dependabot::Package::PackageRelease])
          )
        end

        # Cargo's selection can age out of cooldown during resolution. Remember which
        # releases were excluded by cooldown specifically, not by another filter.
        sig { override.params(release: Dependabot::Package::PackageRelease).returns(T::Boolean) }
        def in_cooldown_period?(release)
          return super if dependency.top_level?
          return true if @cooling_releases&.include?(release)
          return false unless super

          @cooling_releases ||= T.let(Set.new, T.nilable(T::Set[Dependabot::Package::PackageRelease]))
          @cooling_releases.add(release)
          true
        end

        sig { override.returns(T::Boolean) }
        def wants_prerelease?
          return true if dependency.numeric_version&.prerelease?

          dependency.requirements.any? do |req|
            reqs = (req.requirement_string || "").split(",").map(&:strip)
            reqs.any? { |r| r.match?(/[A-Za-z]/) }
          end
        end

        sig { override.returns(T::Boolean) }
        def cooldown_enabled?
          true
        end

        private

        sig { returns(T::Boolean) }
        def any_upgrades_excluded_by_cooldown?
          cooling_releases = @cooling_releases
          return false unless cooling_releases

          locked_version = dependency.numeric_version
          # Without a comparable locked version, we cannot rule out a fallback.
          return true unless locked_version

          cooling_releases.any? { |release| release.version > locked_version }
        end

        # Cargo.lock still identifies crates.io when [source.crates-io] redirects it
        # to another location directly or through replace-with.
        sig { params(locked_source: String).returns(T::Boolean) }
        def can_use_crates_io_metadata?(locked_source)
          return false unless locked_source == CRATES_IO_LOCKFILE_SOURCE ||
                              locked_source == Package::PackageDetailsFetcher::CRATES_IO_INDEX
          return false if dependency.source_string("index")

          dependency_files.none? { |file| declares_crates_io_replacement?(file) }
        end

        sig { params(file: Dependabot::DependencyFile).returns(T::Boolean) }
        def declares_crates_io_replacement?(file)
          return false unless file.name.end_with?(".cargo/config.toml")

          config = T.cast(TomlRB.parse(T.must(file.content)), T::Hash[String, Object])
          sources = config["source"]
          return false unless sources.is_a?(Hash)

          crates_io = T.let(sources["crates-io"], Object)
          return false unless crates_io.is_a?(Hash)

          override_keys = %w(replace-with local-registry directory registry git)
          override_keys.any? { |key| crates_io.key?(key) }
        rescue TomlRB::Error => e
          raise Dependabot::DependencyFileNotParseable.new(
            file.name,
            "Failed to parse Cargo config file: #{e.message}"
          )
        end

        sig { returns(Dependabot::Dependency) }
        attr_reader :dependency

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        attr_reader :dependency_files

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig { returns(T::Array[String]) }
        attr_reader :ignored_versions

        sig { returns(T::Array[Dependabot::SecurityAdvisory]) }
        attr_reader :security_advisories

        sig do
          override.params(releases: T::Array[Dependabot::Package::PackageRelease])
                  .returns(T::Array[Dependabot::Package::PackageRelease])
        end
        def apply_post_fetch_lowest_security_fix_versions_filter(releases)
          filter_prerelease_versions(releases)
        end
      end
    end
  end
end
