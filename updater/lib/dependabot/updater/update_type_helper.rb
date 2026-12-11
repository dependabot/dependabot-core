# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/config/ignore_condition"
require "dependabot/utils"

module Dependabot
  class Updater
    # UpdateTypeHelper provides utilities for determining the update type (major, minor, patch)
    # of a dependency change. It works with different version class implementations across
    # ecosystems and provides fallback semantic versioning detection.
    module UpdateTypeHelper
      extend T::Sig

      SEMVER_MAJOR = "major"
      SEMVER_MINOR = "minor"
      SEMVER_PATCH = "patch"

      ALL_SEMVER_UPDATE_TYPES = T.let(
        [
          Dependabot::Config::IgnoreCondition::MAJOR_VERSION_TYPE,
          Dependabot::Config::IgnoreCondition::MINOR_VERSION_TYPE,
          Dependabot::Config::IgnoreCondition::PATCH_VERSION_TYPE
        ].freeze,
        T::Array[String]
      )

      # Represents semantic version components (major, minor, patch)
      class SemverParts < T::Struct
        const :major, Integer
        const :minor, Integer
        const :patch, Integer
      end

      sig { params(dep: Dependabot::Dependency).returns(T.nilable(T.class_of(Dependabot::Version))) }
      def version_class_for(dep)
        Dependabot::Utils.version_class_for_package_manager(dep.package_manager)
      end

      sig do
        params(
          version_class: T.class_of(Dependabot::Version),
          prev_str: String,
          curr_str: String
        ).returns(T.nilable(String))
      end
      def update_type_from_class(version_class, prev_str, curr_str)
        result = version_class.update_type(prev_str, curr_str)
        if result.nil?
          Dependabot.logger.info(
            "Version class #{version_class} could not determine update type for #{prev_str} -> #{curr_str}"
          )
        end
        result
      end

      sig do
        params(version_class: T.class_of(Dependabot::Version), prev_str: String, curr_str: String)
          .returns(T.nilable([Dependabot::Version, Dependabot::Version]))
      end
      def build_versions(version_class, prev_str, curr_str)
        return nil unless version_class.correct?(prev_str) && version_class.correct?(curr_str)

        [version_class.new(prev_str), version_class.new(curr_str)]
      end

      sig do
        params(prev: Dependabot::Version, curr: Dependabot::Version).returns(T.nilable(String))
      end
      def classify_semver_update(prev, curr)
        prev_parts = semver_parts(prev)
        curr_parts = semver_parts(curr)
        return nil if prev_parts.nil? || curr_parts.nil?

        return SEMVER_MAJOR if curr_parts.major > prev_parts.major
        return SEMVER_MINOR if curr_parts.major == prev_parts.major && curr_parts.minor > prev_parts.minor
        return SEMVER_PATCH if curr_parts.major == prev_parts.major &&
                               curr_parts.minor == prev_parts.minor &&
                               curr_parts.patch > prev_parts.patch
        return SEMVER_PATCH if curr_parts.major == prev_parts.major &&
                               curr_parts.minor == prev_parts.minor &&
                               curr_parts.patch == prev_parts.patch &&
                               extra_segment_update?(prev, curr)

        Dependabot.logger.info(
          "Could not classify semver update: #{prev_parts.major}.#{prev_parts.minor}.#{prev_parts.patch} -> " \
          "#{curr_parts.major}.#{curr_parts.minor}.#{curr_parts.patch}"
        )
        nil
      end

      sig { params(prev: Dependabot::Version, curr: Dependabot::Version).returns(T::Boolean) }
      def extra_segment_update?(prev, curr)
        prev_extra = prev.segments[3..] || []
        curr_extra = curr.segments[3..] || []
        return false if prev_extra.empty? && curr_extra.empty?
        return false unless (prev_extra + curr_extra).all?(Integer)

        prev_numbers = T.cast(prev_extra, T::Array[Integer])
        curr_numbers = T.cast(curr_extra, T::Array[Integer])
        length = [prev_numbers.length, curr_numbers.length].max
        padded_prev = prev_numbers + Array.new(length - prev_numbers.length, 0)
        padded_curr = curr_numbers + Array.new(length - curr_numbers.length, 0)
        (padded_curr <=> padded_prev) == 1
      end

      sig { params(version: Gem::Version).returns(T.nilable(SemverParts)) }
      def semver_parts(version)
        # Normalize the version string by stripping any 'v' prefix
        normalized_version = version.to_s.delete_prefix("v")

        if version.is_a?(Dependabot::Version)
          parts = version.semver_parts
          return SemverParts.new(major: parts[0], minor: parts[1], patch: parts[2]) if parts
        end

        # Parse the normalized version string into numeric segments
        segments = normalized_version.split(".").filter_map do |segment|
          segment.to_i if segment.match?(/^\d+$/)
        end

        return nil if segments.empty?

        major = segments[0] || 0
        minor = segments[1] || 0
        patch = segments[2] || 0

        Dependabot.logger.info(
          "Extracted semver parts from version #{version}: major=#{major}, minor=#{minor}, patch=#{patch}"
        )

        SemverParts.new(major: major, minor: minor, patch: patch)
      end

      # Determines the semver update type ("major", "minor", "patch") for a dependency
      # by comparing its previous and current versions. Returns nil if it cannot be determined.
      sig { params(dep: Dependabot::Dependency).returns(T.nilable(String)) }
      def update_type_for_dependency(dep)
        prev_str = dep.previous_version&.to_s
        curr_str = dep.version&.to_s
        return nil unless prev_str && curr_str

        version_class = version_class_for(dep)
        return nil unless version_class

        update_type = update_type_from_class(version_class, prev_str, curr_str)
        return update_type if update_type

        versions = build_versions(version_class, prev_str, curr_str)
        return nil unless versions

        prev_ver, curr_ver = versions
        classify_semver_update(prev_ver, curr_ver)
      end
    end
  end
end
