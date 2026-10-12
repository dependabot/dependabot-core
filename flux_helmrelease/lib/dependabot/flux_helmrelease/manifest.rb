# typed: strict
# frozen_string_literal: true

require "psych"
require "sorbet-runtime"

require "dependabot/dependency_file"
require "dependabot/logger"

module Dependabot
  module FluxHelmrelease
    # Reads the Flux resources Dependabot cares about out of a (possibly
    # multi-document) YAML file.
    #
    # We walk the Psych AST rather than loading the YAML into Ruby objects so
    # that we know exactly where each chart version lives in the file. That
    # lets the FileUpdater rewrite a single scalar without reformatting the
    # rest of the manifest (comments, quoting, key order, etc).
    #
    # See https://fluxcd.io/flux/components/helm/helmreleases/,
    # https://fluxcd.io/flux/components/source/helmrepositories/ and
    # https://fluxcd.io/flux/components/source/ocirepositories/
    class Manifest
      extend T::Sig

      HELM_RELEASE_API_GROUP = "helm.toolkit.fluxcd.io/"
      SOURCE_API_GROUP = "source.toolkit.fluxcd.io/"

      # A reference to another Flux resource, e.g. `spec.chart.spec.sourceRef`
      # or `spec.chartRef`.
      class Reference < T::Struct
        const :kind, T.nilable(String)
        const :name, T.nilable(String)
        const :namespace, T.nilable(String)
      end

      class HelmRelease < T::Struct
        const :file, String
        const :name, T.nilable(String)
        const :namespace, T.nilable(String)
        # Set for releases that use `spec.chart.spec`, which names the chart
        # and its version and points at the source to fetch it from.
        const :chart, T.nilable(String)
        const :version, T.nilable(String)
        const :version_node, T.nilable(Psych::Nodes::Scalar)
        const :source_ref, T.nilable(Reference)
        # Set for releases that use `spec.chartRef`, which points at an
        # OCIRepository (or HelmChart) that pins the chart version itself.
        const :chart_ref, T.nilable(Reference)
      end

      class HelmRepository < T::Struct
        const :file, String
        const :name, String
        const :namespace, T.nilable(String)
        const :url, String
        const :type, T.nilable(String)

        extend T::Sig

        sig { returns(T::Boolean) }
        def oci?
          type == "oci" || url.start_with?("oci://")
        end
      end

      class OCIRepository < T::Struct
        const :file, String
        const :name, String
        const :namespace, T.nilable(String)
        const :url, String
        const :tag, T.nilable(String)
        const :tag_node, T.nilable(Psych::Nodes::Scalar)
        const :semver, T.nilable(String)
        const :digest, T.nilable(String)
      end

      sig { params(file: Dependabot::DependencyFile).void }
      def initialize(file)
        @file = file
        @helm_releases = T.let([], T::Array[HelmRelease])
        @helm_repositories = T.let([], T::Array[HelmRepository])
        @oci_repositories = T.let([], T::Array[OCIRepository])

        parse
      end

      sig { returns(Dependabot::DependencyFile) }
      attr_reader :file

      sig { returns(T::Array[HelmRelease]) }
      attr_reader :helm_releases

      sig { returns(T::Array[HelmRepository]) }
      attr_reader :helm_repositories

      sig { returns(T::Array[OCIRepository]) }
      attr_reader :oci_repositories

      private

      sig { void }
      def parse
        documents.each do |document|
          root = document.root
          next unless root.is_a?(Psych::Nodes::Mapping)

          api_version = scalar_at(root, "apiVersion").to_s
          kind = scalar_at(root, "kind")

          if api_version.start_with?(HELM_RELEASE_API_GROUP)
            parse_helm_resource(root, kind)
          elsif api_version.start_with?(SOURCE_API_GROUP)
            parse_source_resource(root, kind)
          end
        end
      end

      sig { params(root: Psych::Nodes::Mapping, kind: T.nilable(String)).void }
      def parse_helm_resource(root, kind)
        return unless kind == "HelmRelease"

        @helm_releases << build_helm_release(root)
      end

      sig { params(root: Psych::Nodes::Mapping, kind: T.nilable(String)).void }
      def parse_source_resource(root, kind)
        case kind
        when "HelmRepository"
          repository = build_helm_repository(root)
          @helm_repositories << repository if repository
        when "OCIRepository"
          repository = build_oci_repository(root)
          @oci_repositories << repository if repository
        end
      end

      sig { returns(T::Array[Psych::Nodes::Document]) }
      def documents
        T.cast(Psych.parse_stream(T.must(file.content)).children, T::Array[Psych::Nodes::Document])
      rescue Psych::SyntaxError => e
        # GitOps repos often contain YAML that is only valid after templating
        # (e.g. Helm chart templates), so skip unparseable files rather than
        # failing the whole job.
        Dependabot.logger.warn("Skipping #{file.name}, it could not be parsed as YAML: #{e.message}")
        []
      end

      sig { params(root: Psych::Nodes::Mapping).returns(HelmRelease) }
      def build_helm_release(root)
        chart_spec = node_at(root, %w(spec chart spec))
        version_node = chart_spec && node_at(chart_spec, ["version"])
        version_node = nil unless version_node.is_a?(Psych::Nodes::Scalar)

        HelmRelease.new(
          file: file.name,
          name: scalar_at(root, "metadata", "name"),
          namespace: scalar_at(root, "metadata", "namespace"),
          chart: chart_spec && scalar_at(chart_spec, "chart"),
          version: version_node&.value,
          version_node: version_node,
          source_ref: chart_spec && reference_at(chart_spec, "sourceRef"),
          chart_ref: reference_at(root, "spec", "chartRef")
        )
      end

      sig { params(root: Psych::Nodes::Mapping).returns(T.nilable(HelmRepository)) }
      def build_helm_repository(root)
        name = scalar_at(root, "metadata", "name")
        url = scalar_at(root, "spec", "url")
        return unless name && url

        HelmRepository.new(
          file: file.name,
          name: name,
          namespace: scalar_at(root, "metadata", "namespace"),
          url: url.strip,
          type: scalar_at(root, "spec", "type")
        )
      end

      sig { params(root: Psych::Nodes::Mapping).returns(T.nilable(OCIRepository)) }
      def build_oci_repository(root)
        name = scalar_at(root, "metadata", "name")
        url = scalar_at(root, "spec", "url")
        return unless name && url

        tag_node = node_at(root, %w(spec ref tag))
        tag_node = nil unless tag_node.is_a?(Psych::Nodes::Scalar)

        OCIRepository.new(
          file: file.name,
          name: name,
          namespace: scalar_at(root, "metadata", "namespace"),
          url: url.strip,
          tag: tag_node&.value,
          tag_node: tag_node,
          semver: scalar_at(root, "spec", "ref", "semver"),
          digest: scalar_at(root, "spec", "ref", "digest")
        )
      end

      sig { params(node: Psych::Nodes::Node, path: String).returns(T.nilable(Reference)) }
      def reference_at(node, *path)
        ref = node_at(node, path)
        return unless ref

        Reference.new(
          kind: scalar_at(ref, "kind"),
          name: scalar_at(ref, "name"),
          namespace: scalar_at(ref, "namespace")
        )
      end

      sig { params(node: Psych::Nodes::Node, path: String).returns(T.nilable(String)) }
      def scalar_at(node, *path)
        found = node_at(node, path)
        found.value if found.is_a?(Psych::Nodes::Scalar)
      end

      sig { params(node: Psych::Nodes::Node, path: T::Array[String]).returns(T.nilable(Psych::Nodes::Node)) }
      def node_at(node, path)
        path.reduce(T.let(node, T.nilable(Psych::Nodes::Node))) do |current, key|
          return nil unless current.is_a?(Psych::Nodes::Mapping)

          mapping_value(current, key)
        end
      end

      sig { params(mapping: Psych::Nodes::Mapping, key: String).returns(T.nilable(Psych::Nodes::Node)) }
      def mapping_value(mapping, key)
        mapping.children.each_slice(2) do |key_node, value_node|
          return value_node if key_node.is_a?(Psych::Nodes::Scalar) && key_node.value == key
        end
        nil
      end
    end
  end
end
