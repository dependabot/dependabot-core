# typed: false
# frozen_string_literal: true

require "spec_helper"
require "dependabot/helm"
require "dependabot/metadata_finders"
require "excon"

RSpec.describe Dependabot::Helm::MetadataFinder do
  let(:dependency) do
    Dependabot::Dependency.new(
      name: "opentelemetry-collector",
      version: "0.182.0",
      previous_version: "0.180.0",
      requirements: [{
        file: "Chart.yaml",
        requirement: "0.182.0",
        groups: [],
        source: {
          registry: "https://open-telemetry.github.io/opentelemetry-helm-charts",
          tag: "0.182.0"
        },
        metadata: { type: :helm_chart }
      }],
      previous_requirements: [{
        file: "Chart.yaml",
        requirement: "0.180.0",
        groups: [],
        source: {
          registry: "https://open-telemetry.github.io/opentelemetry-helm-charts",
          tag: "0.180.0"
        },
        metadata: { type: :helm_chart }
      }],
      package_manager: "helm"
    )
  end
  let(:finder) do
    metadata_finder = Dependabot::MetadataFinders.for_package_manager("helm")
    metadata_finder.new(dependency: dependency, credentials: [])
  end
  let(:github_releases_url) do
    "https://api.github.com/repos/open-telemetry/opentelemetry-helm-charts/releases?per_page=100"
  end
  let(:index_url) { "https://open-telemetry.github.io/opentelemetry-helm-charts/index.yaml" }
  let(:index_body) do
    {
      "entries" => {
        "opentelemetry-collector" => [
          {
            "version" => "0.182.0",
            "sources" => ["https://github.com/open-telemetry/opentelemetry-helm-charts"],
            "home" => "https://github.com/open-telemetry/helm-chart-home"
          },
          {
            "version" => "0.181.0",
            "sources" => ["https://github.com/open-telemetry/older-chart-source"]
          }
        ]
      }
    }.to_yaml
  end

  before do
    allow(Dependabot::SharedHelpers)
      .to receive(:run_shell_command)
      .and_return({ config: { Labels: {} } }.to_json)
    allow(Excon).to receive(:get)
      .with(
        index_url,
        idempotent: true,
        middlewares: Excon.defaults[:middlewares] + [Excon::Middleware::RedirectFollower]
      )
      .and_return(Excon::Response.new(status: 200, body: index_body))

    stub_request(:get, github_releases_url)
      .to_return(
        status: 200,
        body: [
          {
            tag_name: "opentelemetry-collector-0.182.0",
            name: "opentelemetry-collector 0.182.0",
            body: "Release notes for 0.182.0"
          },
          {
            tag_name: "opentelemetry-collector-0.181.0",
            name: "opentelemetry-collector 0.181.0",
            body: "Release notes for 0.181.0"
          }
        ].to_json,
        headers: { "Content-Type" => "application/json" }
      )
  end

  it "resolves the upstream source URL" do
    expect(finder.source_url)
      .to eq("https://github.com/open-telemetry/opentelemetry-helm-charts")
  end

  it "includes the upstream release notes between the current and updated versions" do
    expect(finder.releases_text)
      .to include("Release notes for 0.181.0", "Release notes for 0.182.0")
  end

  context "when the index entry has no source metadata" do
    let(:index_body) do
      {
        "entries" => {
          "opentelemetry-collector" => [{ "version" => "0.182.0" }]
        }
      }.to_yaml
    end

    it "does not resolve a source" do
      expect(finder.source_url).to be_nil
    end
  end

  context "when the index entry only has a home URL" do
    let(:index_body) do
      {
        "entries" => {
          "opentelemetry-collector" => [
            {
              "version" => "0.182.0",
              "home" => "https://github.com/open-telemetry/opentelemetry-helm-charts"
            }
          ]
        }
      }.to_yaml
    end

    it "uses the home URL as the source" do
      expect(finder.source_url)
        .to eq("https://github.com/open-telemetry/opentelemetry-helm-charts")
    end
  end

  context "with an OCI chart repository" do
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "opentelemetry-collector",
        version: "0.182.0",
        requirements: [{
          file: "Chart.yaml",
          requirement: "0.182.0",
          groups: [],
          source: { registry: "oci://ghcr.io/open-telemetry/charts", tag: "0.182.0" },
          metadata: { type: :helm_chart }
        }],
        package_manager: "helm"
      )
    end

    before do
      allow(Dependabot::SharedHelpers)
        .to receive(:run_shell_command)
        .and_return({
          config: {
            Labels: {
              "org.opencontainers.image.source" => "https://github.com/open-telemetry/opentelemetry-helm-charts"
            }
          }
        }.to_json)
    end

    it "continues to resolve the source from OCI image labels" do
      expect(finder.source_url)
        .to eq("https://github.com/open-telemetry/opentelemetry-helm-charts")
    end
  end
end
