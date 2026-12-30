# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/version"
require "dependabot/utils"

# PHP pre-release versions use 1.0.1-rc1 syntax, which Gem::Version
# converts into 1.0.1.pre.rc1. We override the `to_s` method to stop that
# alteration.
#
# Gem::Version also treats every version containing a letter as a pre-release and
# compares letters case-sensitively. Composer does neither: `2.4.4-p1` is a patch
# released after `2.4.4`, and `RC1` is the same stability as `rc1`.
# See https://getcomposer.org/doc/articles/versions.md#stability-constraints

module Dependabot
  module Composer
    class Version < Dependabot::Version
      extend T::Sig

      # Mirrors the classical version pattern of Composer\Semver\VersionParser.
      COMPOSER_PATTERN = /\Av?(?<release>\d{1,5}(?:\.\d+){0,3})
          (?:[._-]?(?<stability>stable|beta|b|rc|alpha|a|patch|pl|p)(?<number>(?:[.-]?\d+)*))?
          (?<dev>[.-]?dev)?\z/ix
      STABLE = 4
      STABILITY_ORDER = T.let(
        {
          "alpha" => 1, "a" => 1,
          "beta" => 2, "b" => 2,
          "rc" => 3,
          "stable" => STABLE,
          "patch" => 5, "pl" => 5, "p" => 5
        }.freeze,
        T::Hash[String, Integer]
      )
      DEV = 0
      # End markers sort `beta-dev` before `beta`, and `beta` before `beta1`.
      DEV_END = -2
      RELEASE_END = -1

      sig { override.params(version: VersionParameter).void }
      def initialize(version)
        @version_string = T.let(version.to_s, String)
        super
      end

      sig { returns(String) }
      def to_s
        @version_string
      end

      sig { returns(T::Boolean) }
      def prerelease?
        key = composer_sort_key
        return super unless key

        T.must(key[4]) < STABLE
      end

      # The release numbers alone, for patch versions as well as pre-releases.
      sig { returns(Version) }
      def release
        numbers = segments.take_while { |segment| segment.is_a?(Integer) }
        return self if numbers.length == segments.length

        T.cast(Version.new(numbers.join(".")), Version)
      end

      sig { params(other: VersionParameter).returns(T.nilable(Integer)) }
      def <=>(other)
        other = Version.new(other.to_s) if other.is_a?(Gem::Version) && !other.is_a?(Version)
        key = composer_sort_key
        other_key = other.composer_sort_key if other.is_a?(Version)
        return super unless key && other_key

        T.cast(key <=> other_key, T.nilable(Integer))
      end

      protected

      # Four release numbers, the stability, then the numbers that follow it.
      # Nil when Composer would not read the version as a classical one.
      sig { returns(T.nilable(T::Array[Integer])) }
      def composer_sort_key
        # Gem::Version, which requirements are built from, rewrites `-` as `.pre.`
        match = COMPOSER_PATTERN.match(@version_string.strip.sub(".pre.", "-"))
        return unless match

        release = T.must(match[:release]).split(".").map(&:to_i)
        release.fill(0, release.length...4) + stability_key(match)
      end

      private

      sig { params(match: MatchData).returns(T::Array[Integer]) }
      def stability_key(match)
        stability = match[:stability]&.downcase
        return [match[:dev] ? DEV : STABLE] if stability.nil?
        return [STABLE] if stability == "stable"

        numbers = match[:number].to_s.split(/\D+/).reject(&:empty?).map(&:to_i)
        [STABILITY_ORDER.fetch(stability), *numbers, match[:dev] ? DEV_END : RELEASE_END]
      end
    end
  end
end

Dependabot::Utils
  .register_version_class("composer", Dependabot::Composer::Version)
