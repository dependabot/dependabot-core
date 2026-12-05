# typed: false
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/flux_helmrelease"
require "dependabot/flux_helmrelease/update_checker"
require "dependabot/package/release_cooldown_options"
require "dependabot/security_advisory"
require_common_spec "update_checkers/shared_examples_for_update_checkers"

RSpec.describe Dependabot::FluxHelmrelease::UpdateChecker do
  subject(:checker) do
    described_class.new(
      dependency: dependency,
      dependency_files: [],
      credentials: credentials,
      ignored_versions: ignored_versions,
      security_advisories: security_advisories,
      update_cooldown: update_cooldown
    )
  end

  let(:credentials) { [] }
  let(:ignored_versions) { [] }
  let(:security_advisories) { [] }
  let(:update_cooldown) { nil }
  let(:repository_url) { "https://stefanprodan.github.io/podinfo" }
  let(:index_url) { "#{repository_url}/index.yaml" }
  let(:current_version) { "6.5.4" }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: "podinfo",
      version: current_version,
      requirements: [{
        requirement: current_version,
        file: "apps/release.yaml",
        groups: [],
        source: { type: "helm_repository", url: repository_url }
      }],
      package_manager: "flux_helmrelease"
    )
  end

  before do
    stub_request(:get, index_url).to_return(status: 200, body: fixture("index", "podinfo.yaml"))
    allow(Time).to receive(:now).and_return(Time.parse("2024-04-01T09:00:00Z"))
  end

  it_behaves_like "an update checker"

  describe "#latest_version" do
    subject(:latest_version) { checker.latest_version }

    it "returns the latest stable version" do
      expect(latest_version).to eq(Dependabot::FluxHelmrelease::Version.new("6.6.1"))
    end

    context "when the repository URL has a trailing slash" do
      let(:repository_url) { "https://stefanprodan.github.io/podinfo/" }

      before do
        stub_request(:get, "https://stefanprodan.github.io/podinfo/index.yaml")
          .to_return(status: 200, body: fixture("index", "podinfo.yaml"))
      end

      it { is_expected.to eq(Dependabot::FluxHelmrelease::Version.new("6.6.1")) }
    end

    context "when the current version is a pre-release" do
      let(:current_version) { "7.0.0-alpha.1" }

      it "considers pre-releases" do
        expect(latest_version).to eq(Dependabot::FluxHelmrelease::Version.new("7.0.0-rc.1"))
      end
    end

    context "with an ignored version" do
      let(:ignored_versions) { [">= 6.6.1"] }

      it { is_expected.to eq(Dependabot::FluxHelmrelease::Version.new("6.6.0")) }
    end

    context "with a cooldown" do
      let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7) }

      it "skips versions released during the cooldown" do
        expect(latest_version).to eq(Dependabot::FluxHelmrelease::Version.new("6.6.0"))
      end
    end

    context "with a semver-specific cooldown" do
      let(:update_cooldown) do
        Dependabot::Package::ReleaseCooldownOptions.new(semver_minor_days: 7, semver_patch_days: 1)
      end

      it "applies the cooldown for the type of update" do
        expect(latest_version).to eq(Dependabot::FluxHelmrelease::Version.new("6.6.0"))
      end
    end

    context "when the chart isn't in the index" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "unknown",
          version: "1.0.0",
          requirements: [{
            requirement: "1.0.0",
            file: "apps/release.yaml",
            groups: [],
            source: { type: "helm_repository", url: repository_url }
          }],
          package_manager: "flux_helmrelease"
        )
      end

      it { is_expected.to be_nil }
    end

    context "when the index can't be found" do
      before { stub_request(:get, index_url).to_return(status: 404) }

      it { is_expected.to be_nil }
    end

    context "when the repository requires authentication" do
      before { stub_request(:get, index_url).to_return(status: 401) }

      it "raises an authentication error" do
        expect { latest_version }.to raise_error(Dependabot::PrivateSourceAuthenticationFailure)
      end

      context "with a matching helm_registry credential" do
        let(:credentials) do
          [Dependabot::Credential.new(
            {
              "type" => "helm_registry",
              "url" => "https://stefanprodan.github.io",
              "username" => "user",
              "password" => "secret"
            }
          )]
        end

        before do
          stub_request(:get, index_url)
            .with(basic_auth: %w(user secret))
            .to_return(status: 200, body: fixture("index", "podinfo.yaml"))
        end

        it "authenticates" do
          expect(latest_version).to eq(Dependabot::FluxHelmrelease::Version.new("6.6.1"))
        end
      end
    end
  end

  context "with a chart from an OCI registry" do
    subject(:latest_version) { checker.latest_version }

    let(:repository_url) { "oci://ghcr.io/stefanprodan/charts/podinfo" }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "podinfo",
        version: current_version,
        requirements: [{
          requirement: current_version,
          file: "apps/release.yaml",
          groups: [],
          source: { type: "oci_registry", url: repository_url }
        }],
        package_manager: "flux_helmrelease"
      )
    end
    let(:registry_url) { "https://ghcr.io/v2/stefanprodan/charts/podinfo" }
    let(:tags) { %w(5.2.1 6.5.4 6.6.0 6.6.1 6.6.2_build.1 7.0.0-rc.1 sha256-abc.sig latest) }

    def stub_manifest(tag, created: nil)
      annotations = { "org.opencontainers.image.source" => "https://github.com/stefanprodan/podinfo" }
      annotations["org.opencontainers.image.created"] = created if created
      stub_request(:get, "#{registry_url}/manifests/#{tag}").to_return(
        status: 200,
        headers: { "Content-Type" => "application/vnd.oci.image.manifest.v1+json" },
        body: {
          schemaVersion: 2,
          mediaType: "application/vnd.oci.image.manifest.v1+json",
          config: { mediaType: "application/vnd.cncf.helm.config.v1+json", digest: "sha256:abc", size: 1 },
          layers: [],
          annotations: annotations
        }.to_json
      )
    end

    before do
      stub_request(:get, "#{registry_url}/tags/list").to_return(
        status: 401,
        headers: {
          "WWW-Authenticate" => 'Bearer realm="https://ghcr.io/token",service="ghcr.io",' \
                                'scope="repository:stefanprodan/charts/podinfo:pull"'
        }
      )
      stub_request(:get, "https://ghcr.io/token")
        .with(query: hash_including("service" => "ghcr.io"))
        .to_return(status: 200, body: { token: "anonymous" }.to_json)
      stub_request(:get, "#{registry_url}/tags/list")
        .with(headers: { "Authorization" => "Bearer anonymous" })
        .to_return(status: 200, body: { name: "stefanprodan/charts/podinfo", tags: tags }.to_json)
    end

    it "returns the latest stable version from the registry's tags" do
      expect(latest_version).to eq(Dependabot::FluxHelmrelease::Version.new("6.6.2+build.1"))
    end

    it "doesn't fetch manifests when there is no cooldown" do
      latest_version
      expect(a_request(:get, %r{#{registry_url}/manifests/})).not_to have_been_made
    end

    context "with a cooldown" do
      let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7) }
      let(:tags) { %w(5.2.1 6.5.4 6.6.0 6.6.1 7.0.0-rc.1) }

      before do
        stub_manifest("6.6.0", created: "2024-02-01T09:00:00Z")
        stub_manifest("6.6.1", created: "2024-03-28T09:00:00Z")
      end

      it "skips versions pushed during the cooldown" do
        expect(latest_version).to eq(Dependabot::FluxHelmrelease::Version.new("6.6.0"))
      end

      it "only looks up the dates of versions it could update to" do
        latest_version
        expect(a_request(:get, "#{registry_url}/manifests/5.2.1")).not_to have_been_made
        expect(a_request(:get, "#{registry_url}/manifests/7.0.0-rc.1")).not_to have_been_made
      end

      context "when the newest version is outside the cooldown" do
        let(:tags) { %w(6.5.4 6.6.0 6.6.1 6.7.0) }

        before { stub_manifest("6.7.0", created: "2024-03-01T09:00:00Z") }

        it "doesn't look up the dates of older versions" do
          expect(latest_version).to eq(Dependabot::FluxHelmrelease::Version.new("6.7.0"))
          expect(a_request(:get, "#{registry_url}/manifests/6.6.1")).not_to have_been_made
          expect(a_request(:get, "#{registry_url}/manifests/6.6.0")).not_to have_been_made
        end
      end

      context "when the manifests have no creation date" do
        before { stub_manifest("6.6.1") }

        it "doesn't hold back the update" do
          expect(latest_version).to eq(Dependabot::FluxHelmrelease::Version.new("6.6.1"))
        end
      end
    end

    context "when the registry requires authentication" do
      before do
        stub_request(:get, "https://ghcr.io/token")
          .with(query: hash_including("service" => "ghcr.io"))
          .to_return(status: 401)
      end

      it "raises an authentication error" do
        expect { latest_version }.to raise_error(Dependabot::PrivateSourceAuthenticationFailure)
      end

      context "with a docker_registry credential for the registry" do
        let(:credentials) do
          [Dependabot::Credential.new(
            { "type" => "docker_registry", "registry" => "ghcr.io", "username" => "user", "password" => "secret" }
          )]
        end

        before do
          stub_request(:get, "https://ghcr.io/token")
            .with(query: hash_including("service" => "ghcr.io"), basic_auth: %w(user secret))
            .to_return(status: 200, body: { token: "anonymous" }.to_json)
        end

        it "authenticates" do
          expect(latest_version).to eq(Dependabot::FluxHelmrelease::Version.new("6.6.2+build.1"))
        end
      end
    end

    context "when the chart doesn't exist" do
      before do
        stub_request(:get, "#{registry_url}/tags/list")
          .with(headers: { "Authorization" => "Bearer anonymous" })
          .to_return(status: 404)
      end

      it { is_expected.to be_nil }
    end
  end

  describe "#can_update?" do
    subject { checker.can_update?(requirements_to_unlock: :own) }

    it { is_expected.to be(true) }

    context "when the chart is up to date" do
      let(:current_version) { "6.6.1" }

      it { is_expected.to be(false) }
    end
  end

  describe "#lowest_security_fix_version" do
    subject { checker.lowest_security_fix_version }

    let(:security_advisories) do
      [
        Dependabot::SecurityAdvisory.new(
          dependency_name: "podinfo",
          package_manager: "flux_helmrelease",
          vulnerable_versions: ["< 6.6.0"]
        )
      ]
    end

    it { is_expected.to eq(Dependabot::FluxHelmrelease::Version.new("6.6.0")) }
  end

  describe "#updated_requirements" do
    subject(:updated_requirements) { checker.updated_requirements }

    it "updates the chart version" do
      expect(updated_requirements).to eq(
        [{
          requirement: "6.6.1",
          file: "apps/release.yaml",
          groups: [],
          source: { type: "helm_repository", url: repository_url }
        }]
      )
    end

    context "when the dependency is vulnerable" do
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: "podinfo",
            package_manager: "flux_helmrelease",
            vulnerable_versions: ["< 6.6.0"]
          )
        ]
      end

      it "updates to the lowest fixed version" do
        expect(updated_requirements.map { |r| r[:requirement] }).to eq(["6.6.0"])
      end
    end

    context "when the chart comes from several repositories" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "podinfo",
          version: "6.5.4",
          requirements: [
            {
              requirement: "6.5.4",
              file: "apps/release.yaml",
              groups: [],
              source: { type: "helm_repository", url: repository_url }
            },
            {
              requirement: "1.0.0",
              file: "apps/mirror.yaml",
              groups: [],
              source: { type: "helm_repository", url: "https://charts.example.com" }
            }
          ],
          package_manager: "flux_helmrelease"
        )
      end

      it "only updates the occurrences from the checked repository" do
        expect(updated_requirements.map { |r| r[:requirement] }).to eq(["6.6.1", "1.0.0"])
      end
    end
  end
end
