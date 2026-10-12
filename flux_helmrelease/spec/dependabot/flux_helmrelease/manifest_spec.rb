# typed: false
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency_file"
require "dependabot/flux_helmrelease/manifest"

RSpec.describe Dependabot::FluxHelmrelease::Manifest do
  subject(:manifest) { described_class.new(Dependabot::DependencyFile.new(name: "flux.yaml", content: content)) }

  describe "#helm_releases" do
    context "with a release using spec.chart.spec" do
      let(:content) do
        <<~YAML
          apiVersion: helm.toolkit.fluxcd.io/v2
          kind: HelmRelease
          metadata:
            name: podinfo
            namespace: default
          spec:
            chart:
              spec:
                chart: podinfo
                version: "6.5.4"
                sourceRef:
                  kind: HelmRepository
                  name: podinfo
                  namespace: flux-system
        YAML
      end

      it "reads the release" do
        release = manifest.helm_releases.first

        expect(manifest.helm_releases.length).to eq(1)
        expect(release.file).to eq("flux.yaml")
        expect(release.name).to eq("podinfo")
        expect(release.namespace).to eq("default")
        expect(release.chart).to eq("podinfo")
        expect(release.version).to eq("6.5.4")
        expect(release.source_ref).to have_attributes(kind: "HelmRepository", name: "podinfo", namespace: "flux-system")
        expect(release.chart_ref).to be_nil
      end

      it "records where the version is written, including its quotes" do
        node = manifest.helm_releases.first.version_node

        expect(node.start_line).to eq(9)
        expect(content.lines[node.start_line][node.start_column...node.end_column]).to eq('"6.5.4"')
      end
    end

    context "with a release using spec.chartRef" do
      let(:content) do
        <<~YAML
          apiVersion: helm.toolkit.fluxcd.io/v2beta2
          kind: HelmRelease
          metadata:
            name: podinfo
          spec:
            chartRef:
              kind: OCIRepository
              name: podinfo
        YAML
      end

      it "reads the reference" do
        release = manifest.helm_releases.first

        expect(release.chart).to be_nil
        expect(release.version).to be_nil
        expect(release.source_ref).to be_nil
        expect(release.chart_ref).to have_attributes(kind: "OCIRepository", name: "podinfo", namespace: nil)
      end
    end

    context "when the version isn't a plain scalar" do
      let(:content) do
        <<~YAML
          apiVersion: helm.toolkit.fluxcd.io/v2
          kind: HelmRelease
          metadata:
            name: podinfo
          spec:
            chart:
              spec:
                chart: podinfo
                version: [6.5.4]
        YAML
      end

      it "doesn't read a version" do
        expect(manifest.helm_releases.first.version).to be_nil
        expect(manifest.helm_releases.first.version_node).to be_nil
      end
    end
  end

  describe "#helm_repositories" do
    let(:content) do
      <<~YAML
        apiVersion: source.toolkit.fluxcd.io/v1
        kind: HelmRepository
        metadata:
          name: podinfo
          namespace: flux-system
        spec:
          url: " https://stefanprodan.github.io/podinfo "
        ---
        apiVersion: source.toolkit.fluxcd.io/v1beta2
        kind: HelmRepository
        metadata:
          name: podinfo-oci
        spec:
          type: oci
          url: oci://ghcr.io/stefanprodan/charts
        ---
        apiVersion: source.toolkit.fluxcd.io/v1
        kind: HelmRepository
        metadata:
          name: no-url
      YAML
    end

    it "reads repositories that have a URL" do
      expect(manifest.helm_repositories.map(&:name)).to eq(%w(podinfo podinfo-oci))
    end

    it "reads their details" do
      http, oci = manifest.helm_repositories

      expect(http.namespace).to eq("flux-system")
      expect(http.url).to eq("https://stefanprodan.github.io/podinfo")
      expect(http).not_to be_oci
      expect(oci.namespace).to be_nil
      expect(oci.type).to eq("oci")
      expect(oci).to be_oci
    end
  end

  describe "#oci_repositories" do
    let(:content) do
      <<~YAML
        apiVersion: source.toolkit.fluxcd.io/v1
        kind: OCIRepository
        metadata:
          name: podinfo
          namespace: flux-system
        spec:
          url: oci://ghcr.io/stefanprodan/charts/podinfo
          ref:
            tag: 6.5.4
            semver: ">=6.0.0"
            digest: sha256:abc
      YAML
    end

    it "reads the repository and its ref" do
      repository = manifest.oci_repositories.first

      expect(repository.name).to eq("podinfo")
      expect(repository.namespace).to eq("flux-system")
      expect(repository.url).to eq("oci://ghcr.io/stefanprodan/charts/podinfo")
      expect(repository.tag).to eq("6.5.4")
      expect(repository.tag_node.start_line).to eq(8)
      expect(repository.semver).to eq(">=6.0.0")
      expect(repository.digest).to eq("sha256:abc")
    end
  end

  context "with resources that aren't Flux resources" do
    let(:content) do
      <<~YAML
        apiVersion: example.com/v1
        kind: HelmRelease
        spec:
          chart:
            spec:
              chart: podinfo
        ---
        apiVersion: source.toolkit.fluxcd.io/v1
        kind: GitRepository
        metadata:
          name: podinfo
        spec:
          url: https://github.com/stefanprodan/podinfo
        ---
        - just
        - a list
        ---
      YAML
    end

    it "ignores them" do
      expect(manifest.helm_releases).to be_empty
      expect(manifest.helm_repositories).to be_empty
      expect(manifest.oci_repositories).to be_empty
    end
  end

  context "with a file that isn't valid YAML" do
    let(:content) { "kind: HelmRelease\nname: {{ .Release.Name }" }

    it "logs a warning and reads nothing" do
      expect(Dependabot.logger).to receive(:warn).with(/Skipping flux.yaml/)

      expect(manifest.helm_releases).to be_empty
    end
  end
end
