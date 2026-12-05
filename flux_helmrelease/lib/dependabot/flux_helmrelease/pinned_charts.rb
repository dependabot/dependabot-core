# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/logger"
require "dependabot/flux_helmrelease/manifest"
require "dependabot/flux_helmrelease/oci_registry"

module Dependabot
  module FluxHelmrelease
    # Finds every chart version that HelmReleases pin, across a set of
    # manifests, and resolves the source each chart is fetched from.
    #
    # The FileParser turns these into dependencies and the FileUpdater uses
    # them to find the scalars to rewrite, so both always agree on where a
    # chart's version lives and where it comes from. There are two layouts:
    #
    # - `spec.chart.spec`: the HelmRelease names the chart and its version,
    #   and its `sourceRef` points at a HelmRepository, which is either an
    #   HTTP repository (with an index.yaml) or an OCI registry.
    # - `spec.chartRef`: the HelmRelease points at an OCIRepository, whose
    #   `spec.url` is the chart's OCI artifact and `spec.ref.tag` its version.
    class PinnedCharts
      extend T::Sig

      HELM_REPOSITORY_SOURCE = "helm_repository"
      OCI_REGISTRY_SOURCE = "oci_registry"

      class PinnedChart < T::Struct
        const :chart, String
        const :version, String
        # The scalar holding the version, in `file`. For the chartRef layout
        # that's the OCIRepository's `spec.ref.tag`, not the HelmRelease.
        const :node, Psych::Nodes::Scalar
        # Whether the scalar holds an OCI tag rather than a chart version.
        # Tags can't contain "+", so Helm writes build metadata with a "_".
        const :oci_tag, T::Boolean, default: false
        const :file, String
        const :source_type, String
        # The HelmRepository URL for HTTP repositories, or the chart's full
        # OCI reference (e.g. oci://ghcr.io/stefanprodan/charts/podinfo).
        const :source_url, String

        extend T::Sig

        sig { returns(T::Hash[Symbol, String]) }
        def source
          { type: source_type, url: source_url }
        end

        # How a chart version is written in the file.
        sig { params(version: String).returns(String) }
        def written_as(version)
          oci_tag ? OciRegistry.version_to_tag(version) : version
        end
      end

      sig { params(manifests: T::Array[Manifest]).void }
      def initialize(manifests)
        @manifests = manifests
      end

      sig { returns(T::Array[PinnedChart]) }
      def all
        @all ||= T.let(
          helm_releases.filter_map { |release| pinned_chart_for(release) }.uniq do |pin|
            # An OCIRepository may be referenced by several HelmReleases, but
            # its tag only needs to be updated once.
            [pin.file, pin.node.start_line, pin.node.start_column]
          end,
          T.nilable(T::Array[PinnedChart])
        )
      end

      private

      sig { returns(T::Array[Manifest]) }
      attr_reader :manifests

      sig { params(release: Manifest::HelmRelease).returns(T.nilable(PinnedChart)) }
      def pinned_chart_for(release)
        if release.chart_ref
          pinned_chart_from_chart_ref(release)
        elsif release.chart
          pinned_chart_from_chart_spec(release)
        end
      end

      sig { params(release: Manifest::HelmRelease).returns(T.nilable(PinnedChart)) }
      def pinned_chart_from_chart_spec(release)
        chart = T.must(release.chart)
        version = release.version
        node = release.version_node
        return unless version && node

        repository = find_source(release, release.source_ref, "HelmRepository", helm_repositories)
        unless repository.is_a?(Manifest::HelmRepository)
          log_skip(release, "could not find the HelmRepository it references")
          return
        end

        source_type, source_url =
          if repository.oci?
            [OCI_REGISTRY_SOURCE, "#{repository.url.chomp('/')}/#{chart}"]
          else
            [HELM_REPOSITORY_SOURCE, repository.url]
          end

        PinnedChart.new(
          chart: chart,
          version: version,
          node: node,
          file: release.file,
          source_type: source_type,
          source_url: source_url
        )
      end

      sig { params(release: Manifest::HelmRelease).returns(T.nilable(PinnedChart)) }
      def pinned_chart_from_chart_ref(release)
        repository = find_source(release, release.chart_ref, "OCIRepository", oci_repositories)
        unless repository.is_a?(Manifest::OCIRepository)
          log_skip(release, "could not find the OCIRepository it references")
          return
        end

        # Flux gives `ref.digest` and then `ref.semver` precedence over
        # `ref.tag`, so the tag is only the effective version without them.
        tag = repository.tag
        node = repository.tag_node
        unless tag && node && repository.digest.nil? && repository.semver.nil?
          log_skip(release, "its OCIRepository is not pinned to a tag")
          return
        end

        PinnedChart.new(
          chart: T.must(repository.url.chomp("/").split("/").last),
          version: OciRegistry.tag_to_version(tag),
          node: node,
          oci_tag: true,
          file: repository.file,
          source_type: OCI_REGISTRY_SOURCE,
          source_url: repository.url
        )
      end

      # Resolves the source a HelmRelease reference points at.
      #
      # Flux defaults a reference's namespace to the HelmRelease's namespace,
      # but namespaces are commonly omitted from manifests and set by a
      # Kustomization instead. When we can't tell namespaces apart we still
      # accept a match, provided every candidate agrees on the URL.
      sig do
        params(
          release: Manifest::HelmRelease,
          reference: T.nilable(Manifest::Reference),
          kind: String,
          sources: T::Array[T.any(Manifest::HelmRepository, Manifest::OCIRepository)]
        ).returns(T.nilable(T.any(Manifest::HelmRepository, Manifest::OCIRepository)))
      end
      def find_source(release, reference, kind, sources)
        return unless reference && reference.kind == kind

        candidates = sources.select { |source| source.name == reference.name }
        matches = namespace_matches(candidates, reference.namespace || release.namespace)
        matches.first if matches.map(&:url).uniq.one?
      end

      sig do
        params(
          candidates: T::Array[T.any(Manifest::HelmRepository, Manifest::OCIRepository)],
          namespace: T.nilable(String)
        ).returns(T::Array[T.any(Manifest::HelmRepository, Manifest::OCIRepository)])
      end
      def namespace_matches(candidates, namespace)
        exact = candidates.select { |source| source.namespace == namespace }
        return exact if exact.any?

        candidates.select { |source| source.namespace.nil? || namespace.nil? }
      end

      sig { params(release: Manifest::HelmRelease, reason: String).void }
      def log_skip(release, reason)
        Dependabot.logger.info("Skipping HelmRelease #{release.name.inspect} in #{release.file}: #{reason}")
      end

      sig { returns(T::Array[Manifest::HelmRelease]) }
      def helm_releases
        manifests.flat_map(&:helm_releases)
      end

      sig { returns(T::Array[Manifest::HelmRepository]) }
      def helm_repositories
        @helm_repositories ||= T.let(
          manifests.flat_map(&:helm_repositories),
          T.nilable(T::Array[Manifest::HelmRepository])
        )
      end

      sig { returns(T::Array[Manifest::OCIRepository]) }
      def oci_repositories
        @oci_repositories ||= T.let(
          manifests.flat_map(&:oci_repositories),
          T.nilable(T::Array[Manifest::OCIRepository])
        )
      end
    end
  end
end
