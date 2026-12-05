# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/dependency"
require "dependabot/ecosystem"
require "dependabot/file_parsers"
require "dependabot/file_parsers/base"
require "dependabot/file_parsers/base/dependency_set"
require "dependabot/flux_helmrelease/manifest"
require "dependabot/flux_helmrelease/package_manager"
require "dependabot/flux_helmrelease/pinned_charts"
require "dependabot/flux_helmrelease/version"

module Dependabot
  module FluxHelmrelease
    class FileParser < Dependabot::FileParsers::Base
      extend T::Sig

      sig { override.returns(T::Array[Dependabot::Dependency]) }
      def parse
        dependency_set = DependencySet.new

        PinnedCharts.new(manifests).all.each do |pin|
          dependency = build_dependency(pin)
          dependency_set << dependency if dependency
        end

        dependency_set.dependencies
      end

      sig { returns(Dependabot::Ecosystem) }
      def ecosystem
        @ecosystem ||= T.let(
          Dependabot::Ecosystem.new(
            name: ECOSYSTEM,
            package_manager: FluxPackageManager.new
          ),
          T.nilable(Dependabot::Ecosystem)
        )
      end

      private

      sig { params(pin: PinnedCharts::PinnedChart).returns(T.nilable(Dependabot::Dependency)) }
      def build_dependency(pin)
        # Only exact chart versions are supported for now. Ranges (and an
        # omitted version, which Flux treats as "*") already float to new
        # releases, and values substituted by Flux post-build variables (e.g.
        # "${CHART_VERSION}") can't be resolved here.
        unless Version.correct?(pin.version)
          Dependabot.logger.info("Skipping chart #{pin.chart} in #{pin.file}: #{pin.version.inspect} isn't a version")
          return
        end

        Dependabot::Dependency.new(
          name: pin.chart,
          version: pin.version,
          package_manager: "flux_helmrelease",
          requirements: [{
            requirement: pin.version,
            file: pin.file,
            groups: [],
            source: pin.source
          }]
        )
      end

      sig { returns(T::Array[Manifest]) }
      def manifests
        @manifests ||= T.let(
          dependency_files.map { |file| Manifest.new(file) },
          T.nilable(T::Array[Manifest])
        )
      end

      sig { override.void }
      def check_required_files
        return if dependency_files.any?

        raise "No Flux HelmRelease manifests!"
      end
    end
  end
end

Dependabot::FileParsers.register("flux_helmrelease", Dependabot::FluxHelmrelease::FileParser)
