# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/version"
require "dependabot/utils"

# Helm chart versions are SemVer 2 strings, which Helm also accepts with a
# leading "v". Pre-release identifiers are significant for ordering (so
# 7.0.0-rc.1 sorts below 7.0.0), while build metadata is not.
#
# Gem::Version would rewrite "1.0.0-rc.1" as "1.0.0.pre.rc.1" and reject
# "v1.0.0" and "1.0.0+build", so we compare on a normalised string and keep
# the original string for #to_s so that files are rewritten in the same form.
module Dependabot
  module FluxHelmrelease
    class Version < Dependabot::Version
      extend T::Sig

      VERSION_PATTERN = 'v?[0-9]+(?>\.[0-9]+)*' \
                        '(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?' \
                        '(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?'
      ANCHORED_VERSION_PATTERN = /\A\s*(#{VERSION_PATTERN})\s*\z/

      sig { override.params(version: VersionParameter).void }
      def initialize(version)
        @version_string = T.let(version.to_s.strip, String)

        super(T.must(@version_string.delete_prefix("v").split("+").first))
      end

      sig { override.params(version: VersionParameter).returns(Dependabot::FluxHelmrelease::Version) }
      def self.new(version)
        T.cast(super, Dependabot::FluxHelmrelease::Version)
      end

      sig { override.params(version: VersionParameter).returns(T::Boolean) }
      def self.correct?(version)
        return false if version.nil?

        version.to_s.match?(ANCHORED_VERSION_PATTERN)
      end

      sig { override.returns(String) }
      def to_s
        @version_string
      end

      sig { override.returns(String) }
      def inspect # :nodoc:
        "#<#{self.class} #{@version_string}>"
      end
    end
  end
end

Dependabot::Utils.register_version_class("flux_helmrelease", Dependabot::FluxHelmrelease::Version)
