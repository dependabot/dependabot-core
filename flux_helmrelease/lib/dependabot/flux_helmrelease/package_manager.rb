# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/ecosystem"
require "dependabot/flux_helmrelease/version"

module Dependabot
  module FluxHelmrelease
    ECOSYSTEM = "flux_helmrelease"

    class FluxPackageManager < Dependabot::Ecosystem::VersionManager
      extend T::Sig

      NAME = "flux"

      # HelmRelease manifests are read and written without shelling out to
      # the flux or helm CLIs, so we use a placeholder version.
      VERSION = "1.0.0"

      SUPPORTED_VERSIONS = T.let([].freeze, T::Array[Dependabot::Version])

      DEPRECATED_VERSIONS = T.let([].freeze, T::Array[Dependabot::Version])

      sig { void }
      def initialize
        super(
          name: NAME,
          version: Version.new(VERSION),
          deprecated_versions: DEPRECATED_VERSIONS,
          supported_versions: SUPPORTED_VERSIONS
        )
      end

      sig { override.returns(T::Boolean) }
      def deprecated?
        false
      end

      sig { override.returns(T::Boolean) }
      def unsupported?
        false
      end
    end
  end
end
