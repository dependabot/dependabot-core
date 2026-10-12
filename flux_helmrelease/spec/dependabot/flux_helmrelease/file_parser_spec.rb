# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency_file"
require "dependabot/source"
require "dependabot/flux_helmrelease/file_parser"
require_common_spec "file_parsers/shared_examples_for_file_parsers"

RSpec.describe Dependabot::FluxHelmrelease::FileParser do
  subject(:parser) do
    described_class.new(
      dependency_files: dependency_files,
      source: source
    )
  end

  let(:source) do
    Dependabot::Source.new(
      provider: "github",
      repo: "example/gitops",
      directory: "/"
    )
  end

  let(:dependency_files) { [release_file, repository_file] }

  let(:release_file) do
    Dependabot::DependencyFile.new(name: "apps/podinfo/release.yaml", content: release_content)
  end
  let(:repository_file) do
    Dependabot::DependencyFile.new(name: "infrastructure/sources.yaml", content: repository_content)
  end

  let(:version) { '"6.5.4"' }
  let(:source_ref) do
    <<~YAML.chomp
      kind: HelmRepository
              name: podinfo
              namespace: flux-system
    YAML
  end
  let(:release_content) do
    <<~YAML
      apiVersion: helm.toolkit.fluxcd.io/v2
      kind: HelmRelease
      metadata:
        name: podinfo
        namespace: default
      spec:
        interval: 10m
        chart:
          spec:
            chart: podinfo
            version: #{version}
            sourceRef:
              #{source_ref}
    YAML
  end
  let(:repository_content) do
    <<~YAML
      apiVersion: source.toolkit.fluxcd.io/v1
      kind: HelmRepository
      metadata:
        name: podinfo
        namespace: flux-system
      spec:
        interval: 1h
        url: https://stefanprodan.github.io/podinfo
    YAML
  end

  it_behaves_like "a dependency file parser"

  describe "#parse" do
    subject(:dependencies) { parser.parse }

    it "parses the chart dependency" do
      expect(dependencies.length).to eq(1)

      dependency = dependencies.first
      expect(dependency).to be_a(Dependabot::Dependency)
      expect(dependency.name).to eq("podinfo")
      expect(dependency.version).to eq("6.5.4")
      expect(dependency.package_manager).to eq("flux_helmrelease")
      expect(dependency.requirements).to eq(
        [{
          requirement: "6.5.4",
          file: "apps/podinfo/release.yaml",
          groups: [],
          source: { type: "helm_repository", url: "https://stefanprodan.github.io/podinfo" }
        }]
      )
    end

    context "with an unquoted, v-prefixed version" do
      let(:version) { "v6.5.4" }

      it "keeps the version as written" do
        expect(dependencies.map(&:version)).to eq(["v6.5.4"])
      end
    end

    context "with a version range" do
      let(:version) { '">=6.0.0 <7.0.0"' }

      it "ignores the release" do
        expect(dependencies).to be_empty
      end
    end

    context "with a post-build variable as the version" do
      let(:version) { '"${PODINFO_VERSION}"' }

      it "ignores the release" do
        expect(dependencies).to be_empty
      end
    end

    context "when the sourceRef omits the namespace" do
      let(:source_ref) do
        <<~YAML.chomp
          kind: HelmRepository
                  name: podinfo
        YAML
      end

      context "when the repository is in the release's namespace" do
        let(:repository_content) { super().sub("namespace: flux-system", "namespace: default") }

        it "resolves the repository" do
          expect(dependencies.map(&:name)).to eq(["podinfo"])
        end
      end

      context "when the repository is in another namespace" do
        it "does not resolve the repository" do
          expect(dependencies).to be_empty
        end
      end
    end

    context "when the manifests don't set namespaces" do
      let(:release_content) { super().sub("  namespace: default\n", "") }
      let(:repository_content) { super().sub("  namespace: flux-system\n", "") }
      let(:source_ref) do
        <<~YAML.chomp
          kind: HelmRepository
                  name: podinfo
        YAML
      end

      it "resolves the repository by name" do
        expect(dependencies.map(&:name)).to eq(["podinfo"])
      end
    end

    context "when several repositories could match and their URLs differ" do
      let(:release_content) { super().sub("  namespace: default\n", "") }
      let(:source_ref) do
        <<~YAML.chomp
          kind: HelmRepository
                  name: podinfo
        YAML
      end
      let(:repository_content) do
        <<~YAML
          apiVersion: source.toolkit.fluxcd.io/v1
          kind: HelmRepository
          metadata:
            name: podinfo
            namespace: team-a
          spec:
            url: https://charts.example.com/a
          ---
          apiVersion: source.toolkit.fluxcd.io/v1
          kind: HelmRepository
          metadata:
            name: podinfo
            namespace: team-b
          spec:
            url: https://charts.example.com/b
        YAML
      end

      it "doesn't guess" do
        expect(dependencies).to be_empty
      end
    end

    context "with an OCI HelmRepository" do
      let(:repository_content) do
        <<~YAML
          apiVersion: source.toolkit.fluxcd.io/v1
          kind: HelmRepository
          metadata:
            name: podinfo
            namespace: flux-system
          spec:
            type: oci
            url: oci://ghcr.io/stefanprodan/charts/
        YAML
      end

      it "parses the chart, sourced from the registry" do
        expect(dependencies.length).to eq(1)
        expect(dependencies.first.name).to eq("podinfo")
        expect(dependencies.first.version).to eq("6.5.4")
        expect(dependencies.first.requirements).to eq(
          [{
            requirement: "6.5.4",
            file: "apps/podinfo/release.yaml",
            groups: [],
            source: { type: "oci_registry", url: "oci://ghcr.io/stefanprodan/charts/podinfo" }
          }]
        )
      end
    end

    context "when the chart is sourced from a GitRepository" do
      let(:source_ref) do
        <<~YAML.chomp
          kind: GitRepository
                  name: podinfo
                  namespace: flux-system
        YAML
      end

      it "ignores the release" do
        expect(dependencies).to be_empty
      end
    end

    context "when the release uses a chartRef" do
      let(:chart_ref) do
        <<~YAML.chomp
          kind: OCIRepository
              name: podinfo
              namespace: flux-system
        YAML
      end
      let(:release_content) do
        <<~YAML
          apiVersion: helm.toolkit.fluxcd.io/v2
          kind: HelmRelease
          metadata:
            name: podinfo
            namespace: default
          spec:
            interval: 10m
            chartRef:
              #{chart_ref}
        YAML
      end
      let(:ref) { "tag: 6.5.4" }
      let(:repository_content) do
        <<~YAML
          apiVersion: source.toolkit.fluxcd.io/v1
          kind: OCIRepository
          metadata:
            name: podinfo
            namespace: flux-system
          spec:
            interval: 1h
            url: oci://ghcr.io/stefanprodan/charts/podinfo
            layerSelector:
              mediaType: "application/vnd.cncf.helm.chart.content.v1.tar+gzip"
              operation: copy
            ref:
              #{ref}
        YAML
      end

      it "parses the chart from the OCIRepository's tag" do
        expect(dependencies.length).to eq(1)
        expect(dependencies.first.name).to eq("podinfo")
        expect(dependencies.first.version).to eq("6.5.4")
        expect(dependencies.first.requirements).to eq(
          [{
            requirement: "6.5.4",
            file: "infrastructure/sources.yaml",
            groups: [],
            source: { type: "oci_registry", url: "oci://ghcr.io/stefanprodan/charts/podinfo" }
          }]
        )
      end

      context "when the tag has build metadata" do
        let(:ref) { "tag: 6.5.4_build.1" }

        it "reads the tag as a chart version" do
          expect(dependencies.map(&:version)).to eq(["6.5.4+build.1"])
        end
      end

      context "when several releases reference the OCIRepository" do
        let(:release_content) { "#{super()}---\n#{super().sub('name: podinfo', 'name: podinfo-canary')}" }

        it "only reports the tag once" do
          expect(dependencies.flat_map(&:requirements).length).to eq(1)
        end
      end

      context "when the OCIRepository uses a semver range" do
        let(:ref) { 'semver: ">=6.0.0"' }

        it "ignores the release" do
          expect(dependencies).to be_empty
        end
      end

      context "when the OCIRepository is pinned to a digest" do
        let(:ref) do
          <<~YAML.chomp
            tag: 6.5.4
                digest: sha256:0b4a0a1fc5f1d3e7a6fd56e8e0d7d3c6b3e8e4a0fcb3d0f5a5e7c4b2a1f0e9d8
          YAML
        end

        it "ignores the release, since the digest takes precedence" do
          expect(dependencies).to be_empty
        end
      end

      context "when the chartRef points at a HelmChart" do
        let(:chart_ref) do
          <<~YAML.chomp
            kind: HelmChart
                name: podinfo
                namespace: flux-system
          YAML
        end

        it "ignores the release" do
          expect(dependencies).to be_empty
        end
      end

      context "when the OCIRepository isn't referenced by a HelmRelease" do
        let(:release_content) { "" }

        it "ignores it, since it may not hold a chart" do
          expect(dependencies).to be_empty
        end
      end
    end

    context "with multiple documents in one file" do
      let(:dependency_files) do
        [Dependabot::DependencyFile.new(
          name: "podinfo.yaml",
          content: "#{repository_content}---\n#{release_content}---\n" \
                   "#{release_content.sub('name: podinfo', 'name: podinfo-canary').sub('6.5.4', '6.6.0')}"
        )]
      end

      it "parses every release, using the lowest version for the dependency" do
        expect(dependencies.length).to eq(1)
        expect(dependencies.first.version).to eq("6.5.4")
        expect(dependencies.first.requirements.map { |r| r[:requirement] }).to contain_exactly("6.5.4", "6.6.0")
      end
    end

    context "with resources that aren't Flux resources" do
      let(:release_content) do
        <<~YAML
          apiVersion: example.com/v1
          kind: HelmRelease
          spec:
            chart:
              spec:
                chart: podinfo
                version: 6.5.4
                sourceRef:
                  kind: HelmRepository
                  name: podinfo
        YAML
      end

      it "ignores them" do
        expect(dependencies).to be_empty
      end
    end

    context "with a file that isn't valid YAML" do
      let(:dependency_files) do
        [
          release_file,
          repository_file,
          Dependabot::DependencyFile.new(name: "templates/release.yaml", content: "kind: HelmRelease\nname: {{ .x }")
        ]
      end

      it "skips the file" do
        expect(dependencies.map(&:name)).to eq(["podinfo"])
      end
    end
  end

  describe "#ecosystem" do
    it "returns the ecosystem" do
      expect(parser.ecosystem.name).to eq("flux_helmrelease")
      expect(parser.ecosystem.package_manager.name).to eq("flux")
    end
  end
end
