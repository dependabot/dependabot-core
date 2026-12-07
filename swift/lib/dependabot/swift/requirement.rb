# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/requirement"
require "dependabot/utils"
require "dependabot/swift/version"

module Dependabot
  module Swift
    class Requirement < Dependabot::Requirement
      extend T::Sig

      quoted = OPS.keys.map { |k| Regexp.quote(k) }.join("|")
      # Swift requirement grammar (intentionally not strict SemVer): allows multi-segment numeric
      # cores like "4.2.5.1" and dotted prerelease tags like "1.14.a", but still rejects leading
      # zeros and malformed prerelease/build tails.
      num = "(?:0|[1-9][0-9]*)"
      pre_id = "(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
      dotted_pre_id = "\\.(?=[A-Za-z-])#{pre_id}(?:\\.#{pre_id})*"
      version_pattern = "#{num}(?:\\.#{num})*" \
                        "(?:-#{pre_id}(?:\\.#{pre_id})*|#{dotted_pre_id})?" \
                        '(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?'

      PATTERN = /\A\s*(#{quoted})?\s*(#{version_pattern})\s*\z/
      RANGE_REQUIREMENT_PATTERN = /\A\s*(?<operator>>=|>|<=|<)\s*(?<version>\S+)\s*\z/
      NUMERIC_VERSION_PATTERN = /\A\d+(?:\.\d+)*\z/
      LEGACY_PRERELEASE_SENTINEL_PATTERN = /\A\d+(?:\.\d+)?\.a\z/

      # Parse each boundary into a Swift::Version so prerelease boundaries use SemVer section 11 ordering.
      sig { override.params(obj: T.any(Gem::Version, String)).returns([String, Gem::Version]) }
      def self.parse(obj)
        # Preserve a Swift::Version; convert other stable Gem::Versions so the boundary stays orderable.
        return ["=", obj] if obj.is_a?(Swift::Version)

        if obj.is_a?(Gem::Version)
          # Reject prerelease Gem::Versions: #to_s is lossily canonicalized (e.g. "1.0.0-alpha" -> "1.0.0.pre.alpha").
          raise BadRequirementError, "Illformed requirement [#{obj.inspect}]" if obj.prerelease?

          return ["=", Swift::Version.new(obj.to_s)]
        end

        unless (matches = PATTERN.match(obj.to_s))
          raise BadRequirementError, "Illformed requirement [#{obj.inspect}]"
        end

        return DefaultRequirement if matches[1] == ">=" && matches[2] == "0"

        [matches[1] || "=", Swift::Version.new(T.must(matches[2]))]
      end

      # For consistency with other languages, we define a requirements array.
      # Swift doesn't have an `OR` separator for requirements, so it
      # always contains a single element.
      sig { override.params(requirement_string: T.nilable(String)).returns(T::Array[Requirement]) }
      def self.requirements_array(requirement_string)
        [new(normalize_legacy_dotted_prerelease_range(T.must(requirement_string)))]
      end

      sig { params(requirement_string: String).returns(String) }
      def self.normalize_legacy_dotted_prerelease_range(requirement_string)
        requirements = requirement_string.split(",").map(&:strip)
        return requirement_string unless legacy_dotted_prerelease_range?(requirements)

        requirements.map { |requirement| normalize_range_requirement(requirement) }.join(", ")
      end
      private_class_method :normalize_legacy_dotted_prerelease_range

      sig { params(requirements: T::Array[String]).returns(T::Boolean) }
      def self.legacy_dotted_prerelease_range?(requirements)
        requirements.any? do |requirement|
          match = RANGE_REQUIREMENT_PATTERN.match(requirement)
          match && match[:operator] == ">=" &&
            LEGACY_PRERELEASE_SENTINEL_PATTERN.match?(T.must(match[:version]))
        end
      end
      private_class_method :legacy_dotted_prerelease_range?

      sig { params(requirement: String).returns(String) }
      def self.normalize_range_requirement(requirement)
        match = RANGE_REQUIREMENT_PATTERN.match(requirement)
        return requirement unless match

        operator = T.must(match[:operator])
        version = T.must(match[:version])
        sentinel = operator == ">=" && LEGACY_PRERELEASE_SENTINEL_PATTERN.match?(version)
        exclusive_upper = operator == "<" && NUMERIC_VERSION_PATTERN.match?(version)
        return requirement unless sentinel || exclusive_upper

        release = version.delete_suffix(".a").split(".")
        release << "0" while release.length < 3
        "#{operator} #{release.join('.')}-0"
      end
      private_class_method :normalize_range_requirement

      # Patches Gem::Requirement to make it accept requirement strings like
      # "~> 4.2.5, >= 4.2.5.1" without first needing to split them.
      sig { params(requirements: T.any(String, T::Array[String])).void }
      def initialize(*requirements)
        requirements = requirements.flatten.flat_map do |req_string|
          req_string.split(",").map(&:strip)
        end

        super(requirements)
      end
    end
  end
end

Dependabot::Utils
  .register_requirement_class("swift", Dependabot::Swift::Requirement)
