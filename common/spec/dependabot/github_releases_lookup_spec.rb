# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/github_releases_lookup"
require "dependabot/clients/github_with_retries"

RSpec.describe Dependabot::GithubReleasesLookup do
  subject(:lookup) { described_class.new(source_url: source_url, credentials: credentials) }

  let(:credentials) do
    [Dependabot::Credential.new(
      {
        "type" => "git_source",
        "host" => "github.com",
        "username" => "x-access-token",
        "password" => "token"
      }
    )]
  end
  let(:source_url) { "https://github.com/owner/repo" }
  let(:sawyer_agent) { instance_double(Sawyer::Agent) }

  before do
    allow(sawyer_agent).to receive(:parse_links) { |value| [value, {}] }
  end

  def github_release_resource(tag_name:, published_at:)
    Sawyer::Resource.new(
      sawyer_agent,
      { tag_name: tag_name, published_at: published_at, prerelease: false }
    )
  end

  describe "#releases" do
    it "fetches releases from GitHub" do
      published_at = Time.now
      mock_client = instance_double(
        Octokit::Client,
        releases: [github_release_resource(tag_name: "v1.0.0", published_at: published_at)]
      )
      allow(Dependabot::Clients::GithubWithRetries).to receive(:for_source).and_return(mock_client)

      expect(lookup.releases).to contain_exactly(
        have_attributes(tag_name: "v1.0.0", published_at: published_at)
      )
      expect(mock_client).to have_received(:releases).with("owner/repo", per_page: 100)
    end

    it "returns an empty array for a nil releases response" do
      mock_client = instance_double(Octokit::Client, releases: nil)
      allow(Dependabot::Clients::GithubWithRetries).to receive(:for_source).and_return(mock_client)

      expect(lookup.releases).to eq([])
    end

    it "caches the result across multiple calls" do
      mock_client = instance_double(Octokit::Client, releases: [])
      allow(Dependabot::Clients::GithubWithRetries).to receive(:for_source).and_return(mock_client)

      lookup.releases
      lookup.releases

      expect(Dependabot::Clients::GithubWithRetries).to have_received(:for_source).once
    end

    context "with a non-GitHub source" do
      let(:source_url) { "https://gitlab.com/owner/repo" }

      it "returns an empty array without creating a client" do
        allow(Dependabot::Clients::GithubWithRetries).to receive(:for_source)

        expect(lookup.releases).to eq([])
        expect(lookup.releases).to eq([])
        expect(Dependabot::Clients::GithubWithRetries).not_to have_received(:for_source)
      end
    end

    context "without a source URL" do
      let(:source_url) { nil }

      it "returns an empty array" do
        expect(lookup.releases).to eq([])
      end
    end

    it "returns an empty array and caches it on API error" do
      allow(Dependabot::Clients::GithubWithRetries).to receive(:for_source)
        .and_raise(StandardError.new("API rate limit"))

      expect(lookup.releases).to eq([])
      expect(lookup.releases).to eq([])
      expect(Dependabot::Clients::GithubWithRetries).to have_received(:for_source).once
    end
  end

  describe "#find_by_tag" do
    before do
      mock_client = instance_double(
        Octokit::Client,
        releases: [
          github_release_resource(tag_name: "v1.0.0", published_at: Time.now),
          github_release_resource(tag_name: "v2.0.0", published_at: Time.now)
        ]
      )
      allow(Dependabot::Clients::GithubWithRetries).to receive(:for_source).and_return(mock_client)
    end

    it "returns the release with the matching tag name" do
      expect(lookup.find_by_tag("v2.0.0")).to have_attributes(tag_name: "v2.0.0")
    end

    it "returns nil when no release matches" do
      expect(lookup.find_by_tag("v3.0.0")).to be_nil
    end
  end
end
