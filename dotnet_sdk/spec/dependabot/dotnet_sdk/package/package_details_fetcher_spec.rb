# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dotnet_sdk/package/package_details_fetcher"

RSpec.describe Dependabot::DotnetSdk::Package::PackageDetailsFetcher do
  extend T::Sig

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(Dependabot::DotnetSdk::Package::PackageDetailsFetcher) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:fetcher) { described_class.new(dependency: dependency) }

  sig { returns(Dependabot::Dependency) }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: "dotnet-sdk",
      version: "8.0.300",
      requirements: [],
      package_manager: "dotnet_sdk",
      metadata: {
        allow_prerelease: false
      }
    )
  end

  sig { returns(String) }
  let(:releases_index_url) { Dependabot::DotnetSdk::Package::PackageDetailsFetcher::RELEASES_INDEX_URL }

  sig { returns(String) }
  let(:releases_index_body) { fixture("releases", "releases-index-small.json") }
  # rubocop:enable RSpec/ScatteredLet

  before do
    stub_request(:get, releases_index_url)
      .with(headers: { "Accept" => "application/json" })
      .to_return(status: 200, body: releases_index_body)

    stub_request(:get, "https://builds.dotnet.microsoft.com/dotnet/release-metadata/8.0/releases.json")
      .with(headers: { "Accept" => "application/json" })
      .to_return(status: 200, body: fixture("releases", "releases-8.0.json"))

    stub_request(:get, "https://builds.dotnet.microsoft.com/dotnet/release-metadata/9.0/releases.json")
      .with(headers: { "Accept" => "application/json" })
      .to_return(status: 200, body: fixture("releases", "releases-9.0.json"))
  end

  describe "#fetch" do
    context "when releases are successfully fetched" do
      it "returns package details with releases" do
        result = T.must(fetcher.fetch)

        expect(result).to be_a(Dependabot::Package::PackageDetails)
        expect(result.dependency).to eq(dependency)
        expect(result.releases).not_to be_empty
      end

      it "fetches the releases index from the official .NET CDN" do
        fetcher.fetch

        expect(WebMock).to have_requested(
          :get,
          "https://builds.dotnet.microsoft.com/dotnet/release-metadata/releases-index.json"
        ).once
      end

      it "returns releases in descending order by version" do
        result = T.must(fetcher.fetch)
        versions = result.releases.map { |x| x.version.to_s }

        # Versions should be in descending order (latest first)
        expect(versions).to eq(versions.sort { |a, b| T.must(Gem::Version.new(b) <=> Gem::Version.new(a)) })
      end

      it "removes duplicate versions" do
        result = T.must(fetcher.fetch)
        versions = result.releases.map { |x| x.version.to_s }

        expect(versions).to eq(versions.uniq)
      end

      it "includes release dates" do
        result = T.must(fetcher.fetch)

        result.releases.each do |release|
          expect(release.released_at).to be_a(Time)
        end
      end

      it "creates versions using DotnetSdk::Version" do
        result = T.must(fetcher.fetch)

        result.releases.each do |release|
          expect(release.version).to be_a(Dependabot::DotnetSdk::Version)
        end
      end

      it "preserves prerelease version strings" do
        versions = T.must(fetcher.fetch).releases.map { |release| release.version.to_s }

        expect(versions).to include("9.0.100-preview.7.24407.12", "9.0.100-rc.1.24452.12")
      end
    end

    context "when releases index request fails" do
      before do
        stub_request(:get, releases_index_url)
          .with(headers: { "Accept" => "application/json" })
          .to_return(status: 500)
      end

      it "returns empty package details" do
        result = T.must(fetcher.fetch)

        expect(result).to be_a(Dependabot::Package::PackageDetails)
        expect(result.releases).to be_empty
      end
    end

    context "when releases index returns invalid JSON" do
      before do
        stub_request(:get, releases_index_url)
          .with(headers: { "Accept" => "application/json" })
          .to_return(status: 200, body: "invalid json")
      end

      it "raises a JSON parser error" do
        expect { fetcher.fetch }.to raise_error(JSON::ParserError)
      end
    end

    context "when individual release channel request fails" do
      before do
        stub_request(:get, "https://builds.dotnet.microsoft.com/dotnet/release-metadata/8.0/releases.json")
          .with(headers: { "Accept" => "application/json" })
          .to_return(status: 404, body: "")
      end

      it "raises an error due to invalid JSON" do
        expect { fetcher.fetch }.to raise_error(
          Dependabot::DependencyFileNotResolvable,
          /Invalid JSON response from/
        )
      end
    end

    context "when individual release channel returns invalid JSON" do
      before do
        stub_request(:get, "https://builds.dotnet.microsoft.com/dotnet/release-metadata/8.0/releases.json")
          .with(headers: { "Accept" => "application/json" })
          .to_return(status: 200, body: "invalid json")
      end

      it "raises DependencyFileNotResolvable error" do
        expect { fetcher.fetch }.to raise_error(
          Dependabot::DependencyFileNotResolvable,
          /Invalid JSON response from/
        )
      end
    end

    context "with empty releases index" do
      sig { returns(String) }
      let(:releases_index_body) { fixture("releases", "releases-index-empty.json") }

      it "returns empty package details" do
        result = T.must(fetcher.fetch)

        expect(result).to be_a(Dependabot::Package::PackageDetails)
        expect(result.releases).to be_empty
      end
    end

    context "with releases that have legacy SDK format" do
      sig { returns(String) }
      let(:legacy_release_json) do
        {
          "releases" => [
            {
              "release-date" => "2023-01-01",
              "sdk" => {
                "version" => "7.0.100"
              }
            }
          ]
        }.to_json
      end

      before do
        stub_request(:get, "https://builds.dotnet.microsoft.com/dotnet/release-metadata/8.0/releases.json")
          .with(headers: { "Accept" => "application/json" })
          .to_return(status: 200, body: legacy_release_json)
      end

      it "extracts SDK version from legacy format" do
        result = T.must(fetcher.fetch)

        expect(result.releases.map { |x| x.version.to_s }).to include("7.0.100")
      end
    end

    context "with releases that have modern SDKs array format" do
      sig { returns(String) }
      let(:modern_release_json) do
        {
          "releases" => [
            {
              "release-date" => "2023-01-01",
              "sdks" => [
                { "version" => "7.0.101" },
                { "version" => "7.0.102" }
              ]
            }
          ]
        }.to_json
      end

      before do
        stub_request(:get, "https://builds.dotnet.microsoft.com/dotnet/release-metadata/8.0/releases.json")
          .with(headers: { "Accept" => "application/json" })
          .to_return(status: 200, body: modern_release_json)
      end

      it "extracts all SDK versions from modern format" do
        result = T.must(fetcher.fetch)

        versions = result.releases.map { |x| x.version.to_s }
        expect(versions).to include("7.0.101", "7.0.102")
      end
    end

    context "with releases missing required fields" do
      sig { returns(String) }
      let(:incomplete_release_json) do
        {
          "releases" => [
            {
              # Missing release-date
              "sdk" => {
                "version" => "7.0.100"
              }
            },
            {
              "release-date" => "2023-01-01"
              # Missing SDK version
            },
            {
              "release-date" => "2023-01-02",
              "sdks" => [
                { "version" => "7.0.103" },
                {} # SDK without version
              ]
            }
          ]
        }.to_json
      end

      before do
        stub_request(:get, "https://builds.dotnet.microsoft.com/dotnet/release-metadata/8.0/releases.json")
          .with(headers: { "Accept" => "application/json" })
          .to_return(status: 200, body: incomplete_release_json)
      end

      it "skips incomplete releases and extracts valid ones" do
        result = T.must(fetcher.fetch)

        versions = result.releases.map { |x| x.version.to_s }
        expect(versions).to include("7.0.103")
        expect(versions).not_to include("7.0.100") # Missing release-date
      end
    end

    context "with a malformed later channel URL" do
      sig { returns(String) }
      let(:releases_index_body) do
        JSON.generate(
          "releases-index" => [
            { "releases.json" => "https://builds.dotnet.microsoft.com/dotnet/release-metadata/8.0/releases.json" },
            { "releases.json" => ["sentinel-channel-url"] }
          ]
        )
      end

      it "reports the channel field after fetching earlier channels" do
        expect { fetcher.fetch }.to raise_error(
          TypeError, /SDK index releases-index\[1\].releases.json must be a string/
        ) do |error|
          expect(error.message).not_to include("sentinel-channel-url")
        end
        expect(WebMock).to have_requested(
          :get, "https://builds.dotnet.microsoft.com/dotnet/release-metadata/8.0/releases.json"
        ).once
      end
    end

    context "with a malformed modern SDK version" do
      before do
        stub_request(:get, "https://builds.dotnet.microsoft.com/dotnet/release-metadata/8.0/releases.json")
          .to_return(
            status: 200,
            body: '{"releases":[{"release-date":"2024-01-01","sdks":[{"version":["sentinel-sdk-value"]}]}]}'
          )
      end

      it "reports malformed SDK versions with record and field context" do
        expect { fetcher.fetch }.to raise_error(
          TypeError, /SDK channel releases\[0\].sdks\[0\].version must be a string/
        ) do |error|
          expect(error.message).not_to include("sentinel-sdk-value")
        end
      end
    end

    context "with projected channel releases" do
      # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
      sig { returns(String) }
      let(:channel_url) { "https://builds.dotnet.microsoft.com/dotnet/release-metadata/8.0/releases.json" }

      sig { returns(String) }
      let(:releases_index_body) { JSON.generate("releases-index" => [{ "releases.json" => channel_url }]) }

      sig { returns(String) }
      let(:channel_body) { '{"releases":[{"release-date":"2024-01-01","sdk":{"version":"8.0.100"}}]}' }
      # rubocop:enable RSpec/ScatteredLet

      before do
        stub_request(:get, channel_url).to_return(status: 200, body: channel_body)
      end

      context "with legacy, modern and skipped SDK fields" do
        sig { returns(String) }
        let(:channel_body) do
          JSON.generate(
            "releases" => [
              { "release-date" => "2024-01-01", "sdks" => nil, "sdk" => { "version" => "8.0.100" } },
              { "release-date" => "2024-01-02", "sdks" => [], "sdk" => { "version" => "8.0.101" } },
              { "release-date" => "2024-01-03", "sdks" => {}, "sdk" => { "version" => "8.0.102" } },
              {
                "release-date" => "2024-01-04", "sdk" => false,
                "sdks" => [{ "version" => false }, {}, { "version" => "8.0.103", "unused" => false }]
              },
              { "release-date" => false, "sdks" => "unused-bad-shape" },
              { "sdk" => false },
              { "release-date" => { "unused" => "not-a-date" }, "sdk" => {} },
              { "release-date" => "2024-01-05", "sdk" => { "version" => false } }
            ]
          )
        end

        it "preserves selection without inspecting unused fields" do
          result = T.must(fetcher.fetch)

          expect(result.releases.map { |release| release.version.to_s }).to eq(["8.0.103", "8.0.100"])
          expect(result.releases.map(&:released_at)).to eq([Time.utc(2024, 1, 4), Time.utc(2024, 1, 1)])
        end
      end

      context "with unordered and duplicate versions" do
        sig { returns(String) }
        let(:channel_body) do
          JSON.generate(
            "releases" => [
              { "release-date" => "2024-01-01", "sdk" => { "version" => "9.0.100" } },
              { "release-date" => "2024-01-02", "sdk" => { "version" => "8.0.101" } },
              { "release-date" => "2024-01-03", "sdk" => { "version" => "9.0.100" } },
              { "release-date" => "2024-01-04", "sdk" => { "version" => "8.0.103" } }
            ]
          )
        end

        it "keeps version ordering and the last duplicate's date" do
          result = T.must(fetcher.fetch)

          expect(result.releases.map { |release| release.version.to_s }).to eq(["9.0.100", "8.0.103", "8.0.101"])
          expect(result.releases.map(&:released_at))
            .to eq([Time.utc(2024, 1, 3), Time.utc(2024, 1, 4), Time.utc(2024, 1, 2)])
        end
      end

      it "continues decoding valid channel bodies regardless of HTTP status" do
        stub_request(:get, channel_url).to_return(status: 503, body: channel_body)

        expect(T.must(fetcher.fetch).releases.map { |release| release.version.to_s }).to eq(["8.0.100"])
      end

      it "preserves missing and legacy empty channel collections" do
        ["{}", '{"releases":[]}', '{"releases":{}}'].each do |body|
          stub_request(:get, channel_url).to_return(status: 200, body: body)
          result = T.must(described_class.new(dependency: dependency).fetch)

          expect(result.releases).to eq([])
        end
      end

      context "with a legacy empty index collection" do
        sig { returns(String) }
        let(:releases_index_body) { '{"releases-index":{}}' }

        it "returns no releases without requesting a channel" do
          expect(T.must(fetcher.fetch).releases).to eq([])
          expect(WebMock).not_to have_requested(:get, channel_url)
        end
      end

      context "with an invalid date string" do
        # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
        sig { returns(String) }
        let(:channel_body) { '{"releases":[{"release-date":"not-a-date","sdk":{"version":"8.0.100"}}]}' }

        sig { returns(String) }
        let(:releases_index_body) do
          JSON.generate(
            "releases-index" => [
              { "releases.json" => channel_url },
              { "releases.json" => "https://builds.dotnet.microsoft.com/dotnet/release-metadata/9.0/releases.json" }
            ]
          )
        end
        # rubocop:enable RSpec/ScatteredLet

        it "leaves date interpretation until after channel extraction" do
          expect { fetcher.fetch }.to raise_error(ArgumentError)
          expect(WebMock).to have_requested(
            :get, "https://builds.dotnet.microsoft.com/dotnet/release-metadata/9.0/releases.json"
          ).once
        end
      end

      context "with a malformed consumed date" do
        sig { returns(String) }
        let(:channel_body) { '{"releases":[{"release-date":["sentinel-date"],"sdk":{"version":"8.0.100"}}]}' }

        it "reports the field without its value and refetches after repair" do
          expect { fetcher.fetch }.to raise_error(TypeError, /releases\[0\].release-date must be a string/) do |error|
            expect(error.message).not_to include("sentinel-date")
          end

          stub_request(:get, channel_url).to_return(
            status: 200, body: '{"releases":[{"release-date":"2024-01-01","sdk":{"version":"8.0.100"}}]}'
          )
          expect(T.must(fetcher.fetch).releases.map(&:released_at)).to eq([Time.utc(2024, 1, 1)])
          WebMock.assert_requested(:get, channel_url, times: 2)
        end
      end
    end

    context "when memoization is tested" do
      it "returns the same instance when called multiple times" do
        first_result = T.must(fetcher.fetch)
        second_result = T.must(fetcher.fetch)

        expect(first_result).to be(second_result)
        WebMock.assert_requested(:get, releases_index_url, times: 2)
        WebMock.assert_requested(
          :get, "https://builds.dotnet.microsoft.com/dotnet/release-metadata/8.0/releases.json", times: 2
        )
      end
    end
  end
end
