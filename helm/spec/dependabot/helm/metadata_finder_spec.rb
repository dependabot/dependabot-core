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
      version: chart_version,
      previous_version: previous_chart_version,
      requirements: [{
        file: "Chart.yaml",
        requirement: chart_version,
        groups: [],
        source: {
          registry: "https://open-telemetry.github.io/opentelemetry-helm-charts",
          tag: chart_version
        },
        metadata: { type: :helm_chart }
      }],
      previous_requirements: [{
        file: "Chart.yaml",
        requirement: previous_chart_version,
        groups: [],
        source: {
          registry: "https://open-telemetry.github.io/opentelemetry-helm-charts",
          tag: previous_chart_version
        },
        metadata: { type: :helm_chart }
      }],
      package_manager: "helm"
    )
  end
  let(:chart_version) { "0.182.0" }
  let(:previous_chart_version) { "0.180.0" }
  let(:index_current_version) { chart_version }
  let(:index_previous_version) { "0.181.0" }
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
            "version" => index_current_version,
            "sources" => ["https://github.com/open-telemetry/opentelemetry-helm-charts"],
            "home" => "https://github.com/open-telemetry/helm-chart-home"
          },
          {
            "version" => index_previous_version,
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

    stub_request(:get, "https://api.github.com/repos/open-telemetry/opentelemetry-helm-charts")
      .to_return(
        status: 200,
        body: { private: false }.to_json,
        headers: { "Content-Type" => "application/json" }
      )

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

  it "checks repository visibility only once when looking up release notes" do
    expect(finder.releases_text).to include("Release notes for 0.182.0")
    expect(a_request(:get, "https://api.github.com/repos/open-telemetry/opentelemetry-helm-charts"))
      .to have_been_made.once
  end

  context "when the index archive URL points to the chart release repository" do
    let(:index_body) do
      {
        "entries" => {
          "opentelemetry-collector" => [{
            "version" => chart_version,
            "sources" => [
              "https://github.com/open-telemetry/opentelemetry-collector",
              "https://github.com/open-telemetry/opentelemetry-collector-contrib"
            ],
            "home" => "https://opentelemetry.io/",
            "urls" => [
              "https://github.com/open-telemetry/opentelemetry-helm-charts/releases/download/" \
              "opentelemetry-collector-0.182.0/opentelemetry-collector-0.182.0.tgz"
            ]
          }]
        }
      }.to_yaml
    end

    before do
      stub_request(:get, "https://api.github.com/repos/open-telemetry/opentelemetry-collector")
        .to_return(status: 200, body: { private: false }.to_json, headers: { "Content-Type" => "application/json" })
    end

    it "uses the chart release repository for release notes" do
      expect(finder.source_url)
        .to eq("https://github.com/open-telemetry/opentelemetry-helm-charts")
      expect(finder.releases_text).to include("Release notes for 0.182.0")
    end
  end

  context "when the source URL points to a directory in a GitHub repository" do
    let(:trailing_slash) { "" }
    let(:index_body) do
      {
        "entries" => {
          "opentelemetry-collector" => [{
            "version" => chart_version,
            "sources" => ["https://github.com/bitnami/charts/tree/main/bitnami/airflow#{trailing_slash}"]
          }]
        }
      }.to_yaml
    end

    before do
      stub_request(:get, "https://api.github.com/repos/bitnami/charts")
        .to_return(status: 200, body: { private: false }.to_json, headers: { "Content-Type" => "application/json" })
    end

    shared_examples "a complete source directory" do
      it "preserves the repository, branch and full directory" do
        source = finder.send(:source)
        expect(source.repo).to eq("bitnami/charts")
        expect(source.branch).to eq("main")
        expect(source.directory).to eq("bitnami/airflow")
      end
    end

    it_behaves_like "a complete source directory"

    context "with a trailing slash" do
      let(:trailing_slash) { "/" }

      it_behaves_like "a complete source directory"
    end
  end

  context "when a non-GitHub source precedes a GitHub source" do
    let(:index_body) do
      {
        "entries" => {
          "opentelemetry-collector" => [
            {
              "version" => chart_version,
              "sources" => ["https://gitlab.com/open-telemetry/opentelemetry-helm-charts"],
              "home" => "https://github.com/open-telemetry/opentelemetry-helm-charts"
            }
          ]
        }
      }.to_yaml
    end

    it "continues until it finds the GitHub source and its release notes" do
      expect(finder.source_url)
        .to eq("https://github.com/open-telemetry/opentelemetry-helm-charts")
      expect(finder.releases_text).to include("Release notes for 0.182.0")
    end
  end

  context "when the index prefixes the version with v" do
    let(:chart_version) { "1.5.0" }
    let(:previous_chart_version) { "1.4.0" }
    let(:index_current_version) { "v1.5.0" }

    it "matches the normalized version to the dependency" do
      expect(finder.source_url)
        .to eq("https://github.com/open-telemetry/opentelemetry-helm-charts")
    end
  end

  context "when an arbitrary host precedes a GitHub source" do
    let(:index_body) do
      {
        "entries" => {
          "opentelemetry-collector" => [
            {
              "version" => chart_version,
              "sources" => [
                "https://docs.example.com/charts/collector",
                "https://github.com/open-telemetry/opentelemetry-helm-charts"
              ]
            }
          ]
        }
      }.to_yaml
    end

    it "selects GitHub without probing the other host" do
      expect(finder.source_url)
        .to eq("https://github.com/open-telemetry/opentelemetry-helm-charts")
      expect(a_request(:get, %r{https://docs\.example\.com/})).not_to have_been_made
      expect(Excon).not_to have_received(:get).with("https://docs.example.com/status")
    end
  end

  context "when a malformed GitHub URL could trigger enterprise detection" do
    let(:index_body) do
      {
        "entries" => {
          "opentelemetry-collector" => [{
            "version" => chart_version,
            "sources" => [
              malformed_source_url,
              "https://github.com/open-telemetry/opentelemetry-helm-charts"
            ]
          }]
        }
      }.to_yaml
    end

    before do
      allow(Excon).to receive(:get)
        .with(a_string_matching(%r{\Ahttps://[^/]+/status\z}))
        .and_return(Excon::Response.new(status: 404, body: ""))
    end

    shared_examples "a malformed source URL" do
      it "skips it without probing a host and uses the valid GitHub source" do
        expect(finder.source_url)
          .to eq("https://github.com/open-telemetry/opentelemetry-helm-charts")
        expect(Excon).not_to have_received(:get)
          .with(a_string_matching(%r{\Ahttps://(?!github\.com/)[^/]+/status\z}))
      end
    end

    context "with a double slash after github.com" do
      let(:malformed_source_url) { "https://github.com//attacker.example/a/b/" }

      it_behaves_like "a malformed source URL"
    end

    context "with a query URL pointing at another host" do
      let(:malformed_source_url) { "https://github.com/?next=https://internal.example/org/repo" }

      it_behaves_like "a malformed source URL"
    end
  end

  context "when a GitHub URL has a non-default port" do
    let(:index_body) do
      {
        "entries" => {
          "opentelemetry-collector" => [{
            "version" => chart_version,
            "sources" => [
              "https://github.com:1234/owner/repo",
              "https://github.com/good/public"
            ]
          }]
        }
      }.to_yaml
    end

    before do
      %w(1234/owner good/public).each do |repository|
        stub_request(:get, "https://api.github.com/repos/#{repository}")
          .to_return(status: 200, body: { private: false }.to_json, headers: { "Content-Type" => "application/json" })
      end
    end

    it "skips the port URL and selects the valid GitHub source" do
      expect(finder.source_url).to eq("https://github.com/good/public")
      expect(a_request(:get, "https://api.github.com/repos/1234/owner")).not_to have_been_made
    end
  end

  context "when the GitHub source path is only present in the query" do
    let(:index_body) do
      {
        "entries" => {
          "opentelemetry-collector" => [{
            "version" => chart_version,
            "sources" => [
              "https://github.com/?next=https://github.com/other/repo/",
              "https://github.com/good/public"
            ]
          }]
        }
      }.to_yaml
    end

    before do
      %w(other/repo good/public).each do |repository|
        stub_request(:get, "https://api.github.com/repos/#{repository}")
          .to_return(status: 200, body: { private: false }.to_json, headers: { "Content-Type" => "application/json" })
      end
    end

    it "selects the valid path and never looks up the query repository" do
      expect(finder.source_url).to eq("https://github.com/good/public")
      expect(a_request(:get, "https://api.github.com/repos/other/repo")).not_to have_been_made
    end
  end

  context "when a GitHub repository path contains an encoded suffix" do
    let(:index_body) do
      {
        "entries" => {
          "opentelemetry-collector" => [{
            "version" => chart_version,
            "sources" => [
              "https://github.com/owner/repo%2Dother",
              "https://github.com/good/public"
            ]
          }]
        }
      }.to_yaml
    end

    before do
      %w(owner/repo good/public).each do |repository|
        stub_request(:get, "https://api.github.com/repos/#{repository}")
          .to_return(status: 200, body: { private: false }.to_json, headers: { "Content-Type" => "application/json" })
      end
    end

    it "does not resolve the truncated repository before trying the valid source" do
      expect(finder.source_url).to eq("https://github.com/good/public")
      expect(a_request(:get, "https://api.github.com/repos/owner/repo")).not_to have_been_made
    end
  end

  context "when a prerelease and stable version normalize to the same version" do
    let(:chart_version) { "1.5.0" }
    let(:previous_chart_version) { "1.4.0" }
    let(:index_body) do
      {
        "entries" => {
          "opentelemetry-collector" => [
            {
              "version" => "1.5.0-rc.1",
              "sources" => ["https://github.com/open-telemetry/rc-chart-source"]
            },
            {
              "version" => "1.5.0",
              "sources" => ["https://github.com/open-telemetry/stable-chart-source"]
            }
          ]
        }
      }.to_yaml
    end

    before do
      %w(rc-chart-source stable-chart-source).each do |repository|
        stub_request(:get, "https://api.github.com/repos/open-telemetry/#{repository}")
          .to_return(
            status: 200,
            body: { private: false }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end
    end

    it "selects the exact stable version's source" do
      expect(finder.source_url)
        .to eq("https://github.com/open-telemetry/stable-chart-source")
    end
  end

  context "when the dependency prefixes the version with v" do
    let(:chart_version) { "v1.5.0" }
    let(:previous_chart_version) { "v1.4.0" }
    let(:index_current_version) { "1.5.0" }

    it "matches the normalized dependency version to the index" do
      expect(finder.source_url)
        .to eq("https://github.com/open-telemetry/opentelemetry-helm-charts")
    end
  end

  context "when the index contains an unquoted timestamp" do
    let(:index_body) do
      <<~YAML
        entries:
          opentelemetry-collector:
            - version: 0.182.0
              created: 2026-12-01T12:30:45Z
              sources:
                - https://github.com/open-telemetry/opentelemetry-helm-charts
      YAML
    end

    it "still resolves the chart source" do
      expect(finder.source_url)
        .to eq("https://github.com/open-telemetry/opentelemetry-helm-charts")
    end
  end

  context "when the index source is a private GitHub repository" do
    let(:index_body) do
      {
        "entries" => {
          "opentelemetry-collector" => [
            {
              "version" => chart_version,
              "sources" => ["https://github.com/open-telemetry/opentelemetry-helm-charts"]
            }
          ]
        }
      }.to_yaml
    end

    before do
      stub_request(:get, "https://api.github.com/repos/open-telemetry/opentelemetry-helm-charts")
        .to_return(
          status: 200,
          body: { private: true }.to_json,
          headers: { "Content-Type" => "application/json" }
        )
    end

    it "does not fetch or return the repository's release notes" do
      expect(finder.releases_text).to be_nil
      expect(a_request(:get, github_releases_url)).not_to have_been_made
    end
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
