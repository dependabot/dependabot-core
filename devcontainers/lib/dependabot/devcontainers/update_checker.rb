# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/update_checkers"
require "dependabot/update_checkers/base"
require "dependabot/devcontainers/version"
require "dependabot/update_checkers/version_filters"
require "dependabot/devcontainers/requirement"

module Dependabot
  module Devcontainers
    class UpdateChecker < Dependabot::UpdateCheckers::Base
      extend T::Sig

      require_relative "update_checker/latest_version_finder"

      sig { override.returns(T.nilable(T.any(String, Gem::Version))) }
      def latest_version
        @latest_version ||= T.let(T.must(release_versions).last, T.nilable(Gem::Version))
      end

      sig { override.returns(T.nilable(T.any(String, Gem::Version))) }
      def latest_resolvable_version
        latest_version # TODO
      end

      sig { override.returns(T.nilable(Dependabot::Version)) }
      def latest_resolvable_version_with_no_unlock
        raise NotImplementedError
      end

      sig { override.returns(T::Array[Dependabot::DependencyRequirement]) }
      def updated_requirements
        dependency.requirements.map do |requirement|
          original_requirement = requirement.requirement_string
          # Features referenced without a version tag (e.g. "ghcr.io/owner/feature"
          # instead of ".../feature:1") carry no pinned requirement to bump, so leave
          # them unchanged rather than dereferencing a nil pin.
          next requirement if original_requirement.nil?
          next requirement unless version_class.correct?(original_requirement)

          required_version = T.cast(version_class.new(original_requirement), Dependabot::Devcontainers::Version)
          versions = T.cast(release_versions, T::Array[Dependabot::Devcontainers::Version])
          precision_matches = remove_precision_changes(versions, required_version)
          # When the published tags don't include a precision-matching tag (e.g. a feature
          # that only publishes full semver like "1.10.0" but the pin is the major-only ":1"),
          # fall back to truncating the latest version to the required precision so that
          # ":1" stays ":1" within the same major and becomes ":2" on a major bump.
          updated_requirement =
            if precision_matches.any?
              precision_matches.last
            else
              versions.last&.truncate_to_precision_of(required_version)
            end
          Dependabot::DependencyRequirement.create(
            requirement.merge(requirement: updated_requirement&.to_s || original_requirement)
          )
        end
      end

      private

      sig { override.returns(T.nilable(T.any(String, Gem::Version))) }
      def version_from_requirements
        requirements = dependency.requirements.filter_map(&:requirement_string)
        return if requirements.any? { |requirement| !version_class.correct?(requirement) }

        super
      end

      sig { returns(T.nilable(Dependabot::Devcontainers::UpdateChecker::LatestVersionFinder)) }
      def latest_version_finder
        @latest_version_finder ||= T.let(
          LatestVersionFinder.new(
            dependency: dependency,
            credentials: credentials,
            dependency_files: dependency_files,
            security_advisories: security_advisories,
            ignored_versions: ignored_versions,
            raise_on_ignored: raise_on_ignored,
            cooldown_options: update_cooldown
          ),
          T.nilable(Dependabot::Devcontainers::UpdateChecker::LatestVersionFinder)
        )
      end

      sig { returns(T.nilable(T::Array[Dependabot::Version])) }
      def release_versions
        @release_versions ||= T.let(
          T.must(T.must(latest_version_finder).release_versions),
          T.nilable(T::Array[Dependabot::Version])
        )
      end

      sig do
        params(
          versions: T::Array[Dependabot::Devcontainers::Version],
          required_version: Dependabot::Devcontainers::Version
        )
          .returns(T::Array[Dependabot::Devcontainers::Version])
      end
      def remove_precision_changes(versions, required_version)
        versions.select do |version|
          version.same_precision?(required_version)
        end
      end

      sig { override.returns(T::Boolean) }
      def latest_version_resolvable_with_full_unlock?
        false # TODO
      end

      sig { override.returns(T::Array[Dependabot::Dependency]) }
      def updated_dependencies_after_full_unlock
        raise NotImplementedError
      end
    end
  end
end

Dependabot::UpdateCheckers.register("devcontainers", Dependabot::Devcontainers::UpdateChecker)
