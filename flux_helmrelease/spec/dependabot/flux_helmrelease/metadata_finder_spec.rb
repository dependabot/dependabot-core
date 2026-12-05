# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/flux_helmrelease/metadata_finder"
require_common_spec "metadata_finders/shared_examples_for_metadata_finders"

RSpec.describe Dependabot::FluxHelmrelease::MetadataFinder do
  subject(:finder) do
    described_class.new(dependency: dependency, credentials: [])
  end

  let(:repository_url) { "https://stefanprodan.github.io/podinfo" }
  let(:chart) { "podinfo" }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: chart,
      version: "6.6.1",
      previous_version: "6.5.4",
      requirements: [{
        requirement: "6.6.1",
        file: "apps/release.yaml",
        groups: [],
        source: { type: "helm_repository", url: repository_url }
      }],
      previous_requirements: [{
        requirement: "6.5.4",
        file: "apps/release.yaml",
        groups: [],
        source: { type: "helm_repository", url: repository_url }
      }],
      package_manager: "flux_helmrelease"
    )
  end

  before do
    stub_request(:get, "#{repository_url}/index.yaml")
      .to_return(status: 200, body: fixture("index", "podinfo.yaml"))
  end

  it_behaves_like "a dependency metadata finder"

  describe "#source_url" do
    subject { finder.source_url }

    it { is_expected.to eq("https://github.com/stefanprodan/podinfo") }

    context "when the chart doesn't list its sources" do
      let(:chart) { "other-chart" }

      it { is_expected.to be_nil }
    end

    context "with a chart from an OCI registry" do
      let(:repository_url) { "oci://ghcr.io/stefanprodan/charts/podinfo" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: chart,
          version: "6.6.1",
          requirements: [{
            requirement: "6.6.1",
            file: "apps/release.yaml",
            groups: [],
            source: { type: "oci_registry", url: repository_url }
          }],
          package_manager: "flux_helmrelease"
        )
      end

      before do
        stub_request(:get, "https://ghcr.io/v2/stefanprodan/charts/podinfo/manifests/6.6.1").to_return(
          status: 200,
          headers: { "Content-Type" => "application/vnd.oci.image.manifest.v1+json" },
          body: {
            schemaVersion: 2,
            mediaType: "application/vnd.oci.image.manifest.v1+json",
            annotations: { "org.opencontainers.image.source" => "https://github.com/stefanprodan/podinfo" }
          }.to_json
        )
      end

      it { is_expected.to eq("https://github.com/stefanprodan/podinfo") }
    end

    context "when the index can't be fetched" do
      before { stub_request(:get, "#{repository_url}/index.yaml").to_return(status: 500) }

      it { is_expected.to be_nil }
    end
  end
end
