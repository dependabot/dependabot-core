# typed: false
# frozen_string_literal: true

require "json"
require "spec_helper"
require "dependabot/credential"
require "dependabot/dependency"
require "dependabot/flux_helmrelease/package/package_details_fetcher"

RSpec.describe Dependabot::FluxHelmrelease::Package::PackageDetailsFetcher do
  subject(:fetcher) { described_class.new(dependency: dependency, credentials: credentials) }

  let(:credentials) { [] }
  let(:chart) { "podinfo" }
  let(:source) { { type: "helm_repository", url: "https://stefanprodan.github.io/podinfo" } }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: chart,
      version: "6.5.4",
      requirements: [{ requirement: "6.5.4", file: "release.yaml", groups: [], source: source }],
      package_manager: "flux_helmrelease"
    )
  end
  let(:index_url) { "https://stefanprodan.github.io/podinfo/index.yaml" }

  context "with an HTTP HelmRepository" do
    before { stub_request(:get, index_url).to_return(status: 200, body: fixture("index", "podinfo.yaml")) }

    it { is_expected.not_to be_oci }

    describe "#fetch" do
      subject(:releases) { fetcher.fetch.releases }

      it "returns every version in the index" do
        expect(releases.map { |r| r.version.to_s }).to eq(%w(7.0.0-rc.1 6.6.1 6.6.0 6.5.4 5.2.1))
        expect(releases.map(&:version)).to all(be_a(Dependabot::FluxHelmrelease::Version))
      end

      it "reads release dates, whether or not they are quoted" do
        expect(releases.first.released_at).to eq(Time.utc(2024, 3, 30, 9))
        expect(releases[1].released_at).to eq(Time.utc(2024, 3, 28, 9))
      end

      it "reads the download URL" do
        expect(releases.first.url).to eq("https://stefanprodan.github.io/podinfo/podinfo-7.0.0-rc.1.tgz")
      end

      context "when the chart isn't in the index" do
        let(:chart) { "unknown" }

        it { is_expected.to eq([]) }
      end

      context "when the index can't be found" do
        before { stub_request(:get, index_url).to_return(status: 404) }

        it { is_expected.to eq([]) }
      end

      context "when the index isn't valid YAML" do
        before { stub_request(:get, index_url).to_return(status: 200, body: "entries: [") }

        it { is_expected.to eq([]) }
      end

      context "when the repository requires authentication" do
        before { stub_request(:get, index_url).to_return(status: 403) }

        it "raises an authentication error" do
          expect { releases }.to raise_error(Dependabot::PrivateSourceAuthenticationFailure)
        end
      end

      context "with a matching helm_registry credential" do
        let(:credentials) do
          [Dependabot::Credential.new(
            { "type" => "helm_registry", "url" => "https://stefanprodan.github.io", "username" => "u", "password" => "p" }
          )]
        end

        before do
          stub_request(:get, index_url).to_return(status: 401)
          stub_request(:get, index_url)
            .with(basic_auth: %w(u p))
            .to_return(status: 200, body: fixture("index", "podinfo.yaml"))
        end

        it "authenticates" do
          expect(releases.length).to eq(5)
        end
      end
    end

    describe "#index_url" do
      let(:source) { { type: "helm_repository", url: "https://stefanprodan.github.io/podinfo/" } }

      it "handles a trailing slash" do
        expect(fetcher.index_url).to eq(index_url)
      end
    end

    describe "#released_at" do
      it "uses the date from the index" do
        release = fetcher.fetch.releases.first

        expect(fetcher.released_at(release)).to eq(release.released_at)
      end
    end

    describe "#source_code_url" do
      it "reads the version's sources" do
        expect(fetcher.source_code_url("6.5.4")).to eq("https://github.com/stefanprodan/podinfo")
      end

      it "falls back to the newest version" do
        expect(fetcher.source_code_url("0.0.1")).to eq("https://github.com/stefanprodan/podinfo")
      end
    end
  end

  context "with an OCI registry" do
    let(:source) { { type: "oci_registry", url: "oci://ghcr.io/stefanprodan/charts/podinfo" } }
    let(:registry_url) { "https://ghcr.io/v2/stefanprodan/charts/podinfo" }

    before do
      stub_request(:get, "#{registry_url}/tags/list")
        .to_return(status: 200, body: { tags: %w(5.2.1 6.6.0 6.5.4 6.6.1_build.1 sha256-abc.sig latest) }.to_json)
      stub_request(:get, "#{registry_url}/manifests/6.6.1_build.1").to_return(
        status: 200,
        headers: { "Content-Type" => "application/vnd.oci.image.manifest.v1+json" },
        body: {
          schemaVersion: 2,
          mediaType: "application/vnd.oci.image.manifest.v1+json",
          annotations: {
            "org.opencontainers.image.created" => "2024-03-28T09:00:00Z",
            "org.opencontainers.image.url" => "https://github.com/stefanprodan/podinfo"
          }
        }.to_json
      )
    end

    it { is_expected.to be_oci }

    describe "#fetch" do
      subject(:releases) { fetcher.fetch.releases }

      it "returns the version tags, newest first" do
        expect(releases.map { |r| r.version.to_s }).to eq(%w(6.6.1+build.1 6.6.0 6.5.4 5.2.1))
        expect(releases.first.tag).to eq("6.6.1_build.1")
      end

      it "doesn't look up release dates" do
        expect(releases.map(&:released_at)).to all(be_nil)
        expect(a_request(:get, %r{#{registry_url}/manifests/})).not_to have_been_made
      end
    end

    describe "#released_at" do
      it "reads the date from the manifest" do
        expect(fetcher.released_at(fetcher.fetch.releases.first)).to eq(Time.utc(2024, 3, 28, 9))
      end
    end

    describe "#source_code_url" do
      it "reads the manifest's annotations" do
        expect(fetcher.source_code_url("6.6.1+build.1")).to eq("https://github.com/stefanprodan/podinfo")
      end
    end
  end

  context "without a source URL" do
    let(:source) { nil }

    it "raises" do
      expect { fetcher.source_url }.to raise_error(/No chart source found/)
    end
  end
end
