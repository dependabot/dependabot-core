# typed: false
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency_file"
require "dependabot/flux_helmrelease/manifest"
require "dependabot/flux_helmrelease/pinned_charts"

RSpec.describe Dependabot::FluxHelmrelease::PinnedCharts do
  subject(:pinned_charts) { described_class.new(files.map { |file| Dependabot::FluxHelmrelease::Manifest.new(file) }).all }

  let(:files) { [Dependabot::DependencyFile.new(name: "flux.yaml", content: documents.join("---\n"))] }

  def helm_release(name: "podinfo", namespace: "default", source: "kind: HelmRepository\n        name: podinfo")
    <<~YAML
      apiVersion: helm.toolkit.fluxcd.io/v2
      kind: HelmRelease
      metadata:
        name: #{name}
        namespace: #{namespace}
      spec:
        chart:
          spec:
            chart: podinfo
            version: 6.5.4
            sourceRef:
              #{source}
    YAML
  end

  def helm_repository(url:, name: "podinfo", namespace: "default")
    <<~YAML
      apiVersion: source.toolkit.fluxcd.io/v1
      kind: HelmRepository
      metadata:
        name: #{name}
        namespace: #{namespace}
      spec:
        url: #{url}
    YAML
  end

  def chart_ref_release(name: "podinfo")
    <<~YAML
      apiVersion: helm.toolkit.fluxcd.io/v2
      kind: HelmRelease
      metadata:
        name: #{name}
        namespace: flux-system
      spec:
        chartRef:
          kind: OCIRepository
          name: podinfo
    YAML
  end

  def oci_repository(ref: "tag: 6.5.4_build.1")
    <<~YAML
      apiVersion: source.toolkit.fluxcd.io/v1
      kind: OCIRepository
      metadata:
        name: podinfo
        namespace: flux-system
      spec:
        url: oci://ghcr.io/stefanprodan/charts/podinfo
        ref:
          #{ref}
    YAML
  end

  context "with a chart from an HTTP HelmRepository" do
    let(:documents) { [helm_release, helm_repository(url: "https://stefanprodan.github.io/podinfo")] }

    it "pins the release's chart version" do
      pin = pinned_charts.first

      expect(pinned_charts.length).to eq(1)
      expect(pin.chart).to eq("podinfo")
      expect(pin.version).to eq("6.5.4")
      expect(pin.file).to eq("flux.yaml")
      expect(pin.node.value).to eq("6.5.4")
      expect(pin.source).to eq(type: "helm_repository", url: "https://stefanprodan.github.io/podinfo")
      expect(pin.oci_tag).to be(false)
      expect(pin.written_as("6.6.0+build.1")).to eq("6.6.0+build.1")
    end
  end

  context "with a chart from an OCI HelmRepository" do
    let(:documents) { [helm_release, helm_repository(url: "oci://ghcr.io/stefanprodan/charts/")] }

    it "sources the chart from the registry" do
      expect(pinned_charts.first.source).to eq(type: "oci_registry", url: "oci://ghcr.io/stefanprodan/charts/podinfo")
      expect(pinned_charts.first.oci_tag).to be(false)
    end
  end

  context "with a chart from an OCIRepository" do
    let(:documents) { [chart_ref_release, oci_repository] }

    it "pins the OCIRepository's tag" do
      pin = pinned_charts.first

      expect(pin.chart).to eq("podinfo")
      expect(pin.version).to eq("6.5.4+build.1")
      expect(pin.node.value).to eq("6.5.4_build.1")
      expect(pin.source).to eq(type: "oci_registry", url: "oci://ghcr.io/stefanprodan/charts/podinfo")
      expect(pin.oci_tag).to be(true)
      expect(pin.written_as("6.6.0+build.1")).to eq("6.6.0_build.1")
    end

    context "when several releases reference it" do
      let(:documents) { [chart_ref_release, chart_ref_release(name: "canary"), oci_repository] }

      it "pins it once" do
        expect(pinned_charts.length).to eq(1)
      end
    end

    context "when it isn't pinned to a tag" do
      let(:documents) { [chart_ref_release, oci_repository(ref: 'semver: ">=6.0.0"')] }

      it { is_expected.to be_empty }
    end
  end

  context "with a release and its source in different files" do
    let(:files) do
      [
        Dependabot::DependencyFile.new(name: "apps/release.yaml", content: helm_release),
        Dependabot::DependencyFile.new(
          name: "sources/podinfo.yaml",
          content: helm_repository(url: "https://stefanprodan.github.io/podinfo")
        )
      ]
    end

    it "resolves the source" do
      expect(pinned_charts.map(&:file)).to eq(["apps/release.yaml"])
    end
  end

  context "with repositories of the same name in several namespaces" do
    let(:documents) do
      [
        helm_release,
        helm_repository(url: "https://charts.example.com/flux-system", namespace: "flux-system"),
        helm_repository(url: "https://charts.example.com/default", namespace: "default")
      ]
    end

    it "uses the one in the release's namespace" do
      expect(pinned_charts.first.source_url).to eq("https://charts.example.com/default")
    end
  end

  context "when the referenced source can't be found" do
    let(:documents) { [helm_release, helm_repository(url: "https://charts.example.com", name: "other")] }

    it "logs and skips the release" do
      expect(Dependabot.logger).to receive(:info).with(/could not find the HelmRepository/)

      expect(pinned_charts).to be_empty
    end
  end
end
