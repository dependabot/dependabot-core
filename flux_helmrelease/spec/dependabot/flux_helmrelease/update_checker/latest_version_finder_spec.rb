# typed: false
# frozen_string_literal: true

require "json"
require "spec_helper"
require "dependabot/dependency"
require "dependabot/flux_helmrelease"
require "dependabot/flux_helmrelease/update_checker/latest_version_finder"
require "dependabot/package/release_cooldown_options"
require "dependabot/security_advisory"

RSpec.describe Dependabot::FluxHelmrelease::UpdateChecker::LatestVersionFinder do
  subject(:finder) do
    described_class.new(
      dependency: dependency,
      dependency_files: [],
      credentials: [],
      ignored_versions: ignored_versions,
      security_advisories: security_advisories,
      cooldown_options: cooldown_options,
      raise_on_ignored: raise_on_ignored
    )
  end

  let(:ignored_versions) { [] }
  let(:security_advisories) { [] }
  let(:cooldown_options) { nil }
  let(:raise_on_ignored) { false }
  let(:current_version) { "6.5.4" }
  let(:source) { { type: "helm_repository", url: "https://stefanprodan.github.io/podinfo" } }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: "podinfo",
      version: current_version,
      requirements: [{ requirement: current_version, file: "release.yaml", groups: [], source: source }],
      package_manager: "flux_helmrelease"
    )
  end

  def version(string) = Dependabot::FluxHelmrelease::Version.new(string)

  before do
    stub_request(:get, "https://stefanprodan.github.io/podinfo/index.yaml")
      .to_return(status: 200, body: fixture("index", "podinfo.yaml"))
    allow(Time).to receive(:now).and_return(Time.parse("2024-04-01T09:00:00Z"))
  end

  describe "#latest_version" do
    subject { finder.latest_version }

    it { is_expected.to eq(version("6.6.1")) }

    context "when every newer version is ignored" do
      let(:ignored_versions) { [">= 6.5.5"] }
      let(:raise_on_ignored) { true }

      it "raises" do
        expect { finder.latest_version }.to raise_error(Dependabot::AllVersionsIgnored)
      end
    end

    context "when every newer version is in the cooldown" do
      let(:cooldown_options) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 365) }

      it "falls back to the current version, rather than an older one outside the cooldown" do
        expect(finder.latest_version).to eq(version("6.5.4"))
      end
    end

    context "with a cooldown that excludes the chart" do
      let(:cooldown_options) do
        Dependabot::Package::ReleaseCooldownOptions.new(default_days: 365, exclude: ["podinfo"])
      end

      it { is_expected.to eq(version("6.6.1")) }
    end
  end

  describe "#lowest_security_fix_version" do
    subject { finder.lowest_security_fix_version }

    let(:security_advisories) do
      [Dependabot::SecurityAdvisory.new(
        dependency_name: "podinfo",
        package_manager: "flux_helmrelease",
        vulnerable_versions: ["< 6.6.1"]
      )]
    end

    it { is_expected.to eq(version("6.6.1")) }
  end

  context "with a chart from an OCI registry" do
    let(:source) { { type: "oci_registry", url: "oci://ghcr.io/stefanprodan/charts/podinfo" } }
    let(:registry_url) { "https://ghcr.io/v2/stefanprodan/charts/podinfo" }
    let(:cooldown_options) do
      Dependabot::Package::ReleaseCooldownOptions.new(semver_major_days: 7, semver_minor_days: 7)
    end

    def stub_manifest(tag, created)
      stub_request(:get, "#{registry_url}/manifests/#{tag}").to_return(
        status: 200,
        headers: { "Content-Type" => "application/vnd.oci.image.manifest.v1+json" },
        body: {
          schemaVersion: 2,
          mediaType: "application/vnd.oci.image.manifest.v1+json",
          annotations: { "org.opencontainers.image.created" => created }
        }.to_json
      )
    end

    before do
      stub_request(:get, "#{registry_url}/tags/list")
        .to_return(status: 200, body: { tags: %w(6.5.4 6.5.5 6.6.0 6.7.0 7.0.0-rc.1) }.to_json)
      stub_manifest("6.7.0", "2024-03-30T09:00:00Z")
      stub_manifest("6.6.0", "2024-03-29T09:00:00Z")
      stub_manifest("6.5.5", "2024-03-31T09:00:00Z")
    end

    it "applies the cooldown for each type of update" do
      expect(finder.latest_version).to eq(version("6.5.5"))
    end

    it "looks up each version's date once, skipping pre-releases" do
      finder.latest_version

      expect(a_request(:get, "#{registry_url}/manifests/6.7.0")).to have_been_made.once
      expect(a_request(:get, "#{registry_url}/manifests/7.0.0-rc.1")).not_to have_been_made
      expect(a_request(:get, "#{registry_url}/manifests/6.5.4")).not_to have_been_made
    end

    context "with ignored versions" do
      let(:ignored_versions) { [">= 6.7.0"] }

      it "doesn't look up their dates" do
        finder.latest_version

        expect(a_request(:get, "#{registry_url}/manifests/6.7.0")).not_to have_been_made
      end
    end
  end
end
