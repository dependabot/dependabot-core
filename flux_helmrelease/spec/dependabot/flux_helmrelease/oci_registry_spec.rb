# typed: true
# frozen_string_literal: true

require "json"
require "spec_helper"
require "dependabot/credential"
require "dependabot/flux_helmrelease/oci_registry"

RSpec.describe Dependabot::FluxHelmrelease::OciRegistry do
  subject(:registry) { described_class.new(reference: reference, credentials: credentials) }

  let(:reference) { "oci://ghcr.io/stefanprodan/charts/podinfo" }
  let(:credentials) { [] }
  let(:registry_url) { "https://ghcr.io/v2/stefanprodan/charts/podinfo" }

  def stub_manifest(tag, annotations)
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

  describe "#initialize" do
    it "splits the reference into a host and repository" do
      expect(registry.host).to eq("ghcr.io")
      expect(registry.repository).to eq("stefanprodan/charts/podinfo")
    end

    context "with a Docker Hub reference" do
      let(:reference) { "oci://docker.io/bitnamicharts/redis/" }

      it "uses Docker Hub's registry host" do
        expect(registry.host).to eq("registry-1.docker.io")
        expect(registry.repository).to eq("bitnamicharts/redis")
      end
    end

    context "with a reference without a repository" do
      let(:reference) { "oci://ghcr.io" }

      it "raises" do
        expect { registry }.to raise_error(ArgumentError, /Invalid OCI reference/)
      end
    end
  end

  describe ".tag_to_version and .version_to_tag" do
    it "converts between OCI tags and chart versions with build metadata" do
      expect(described_class.tag_to_version("1.2.3_build.1")).to eq("1.2.3+build.1")
      expect(described_class.version_to_tag("1.2.3+build.1")).to eq("1.2.3_build.1")
      expect(described_class.tag_to_version("1.2.3")).to eq("1.2.3")
    end
  end

  describe "#tags" do
    subject(:tags) { registry.tags }

    context "with anonymous token auth" do
      before do
        stub_request(:get, "#{registry_url}/tags/list").to_return(
          status: 401,
          headers: {
            "WWW-Authenticate" => 'Bearer realm="https://ghcr.io/token",service="ghcr.io",' \
                                  'scope="repository:stefanprodan/charts/podinfo:pull"'
          }
        )
        stub_request(:get, "https://ghcr.io/token")
          .with(query: hash_including("service" => "ghcr.io", "scope" => "repository:stefanprodan/charts/podinfo:pull"))
          .to_return(status: 200, body: { token: "anonymous" }.to_json)
        stub_request(:get, "#{registry_url}/tags/list")
          .with(headers: { "Authorization" => "Bearer anonymous" })
          .to_return(status: 200, body: { tags: %w(6.5.4 6.6.0) }.to_json)
      end

      it { is_expected.to eq(%w(6.5.4 6.6.0)) }
    end

    context "with basic auth" do
      let(:credentials) do
        [Dependabot::Credential.new(
          { "type" => "docker_registry", "registry" => "ghcr.io", "username" => "user", "password" => "secret" }
        )]
      end

      before do
        stub_request(:get, "#{registry_url}/tags/list")
          .to_return(status: 401, headers: { "WWW-Authenticate" => 'Basic realm="ghcr.io"' })
        stub_request(:get, "#{registry_url}/tags/list")
          .with(basic_auth: %w(user secret))
          .to_return(status: 200, body: { tags: %w(6.5.4) }.to_json)
      end

      it { is_expected.to eq(%w(6.5.4)) }
    end

    context "when the tags are paginated" do
      before do
        stub_request(:get, "#{registry_url}/tags/list").to_return(
          status: 200,
          headers: { "Link" => '</v2/stefanprodan/charts/podinfo/tags/list?last=6.5.4&n=1>; rel="next"' },
          body: { tags: %w(6.5.4) }.to_json
        )
        stub_request(:get, "#{registry_url}/tags/list?last=6.5.4")
          .to_return(status: 200, body: { tags: %w(6.6.0) }.to_json)
      end

      it "fetches every page" do
        expect(tags).to eq(%w(6.5.4 6.6.0))
      end
    end

    context "when the chart doesn't exist" do
      before { stub_request(:get, "#{registry_url}/tags/list").to_return(status: 404) }

      it { is_expected.to eq([]) }
    end

    context "when access is denied" do
      before { stub_request(:get, "#{registry_url}/tags/list").to_return(status: 403) }

      it "raises an authentication error" do
        expect { tags }.to raise_error(Dependabot::PrivateSourceAuthenticationFailure)
      end
    end

    context "when the registry errors" do
      before { stub_request(:get, "#{registry_url}/tags/list").to_return(status: 502) }

      it "raises a bad response error" do
        expect { tags }.to raise_error(Dependabot::PrivateSourceBadResponse)
      end
    end

    context "when the registry can't be reached" do
      before { stub_request(:get, "#{registry_url}/tags/list").to_timeout }

      it "raises a timeout error" do
        expect { tags }.to raise_error(Dependabot::PrivateSourceTimedOut)
      end
    end
  end

  describe "#annotations and #created_at" do
    before do
      stub_manifest(
        "6.5.4",
        "org.opencontainers.image.created" => "2024-01-01T09:00:00Z",
        "org.opencontainers.image.source" => "https://github.com/stefanprodan/podinfo"
      )
      stub_manifest("6.6.0", "org.opencontainers.image.created" => "not a date")
    end

    it "reads the manifest's annotations" do
      expect(registry.annotations("6.5.4")).to include(
        "org.opencontainers.image.source" => "https://github.com/stefanprodan/podinfo"
      )
      expect(registry.created_at("6.5.4")).to eq(Time.utc(2024, 1, 1, 9))
    end

    it "fetches each manifest once" do
      registry.annotations("6.5.4")
      registry.created_at("6.5.4")

      expect(a_request(:get, "#{registry_url}/manifests/6.5.4")).to have_been_made.once
    end

    it "ignores invalid dates" do
      expect(registry.created_at("6.6.0")).to be_nil
    end

    context "when the manifest can't be fetched" do
      before { stub_request(:get, "#{registry_url}/manifests/6.7.0").to_return(status: 403) }

      it "returns no annotations" do
        expect(registry.annotations("6.7.0")).to eq({})
        expect(registry.created_at("6.7.0")).to be_nil
      end
    end
  end
end
