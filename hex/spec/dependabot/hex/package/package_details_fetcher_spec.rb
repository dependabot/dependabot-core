# typed: strict
# frozen_string_literal: true

require "dependabot/credential"
require "dependabot/dependency_file"
require "dependabot/hex/package/package_details_fetcher"
require "dependabot/hex/version"
require "dependabot/package/package_release"
require "dependabot/registry_client"
require "spec_helper"

RSpec.describe Dependabot::Hex::Package::PackageDetailsFetcher do
  extend T::Sig

  describe "#fetch_package_releases" do
    sig { returns(Dependabot::Hex::Package::PackageDetailsFetcher) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
    subject(:fetcher) { described_class.new(dependency: dependency) }

    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(Dependabot::Dependency) }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: dependency_name,
        version: dependency_version,
        requirements: requirements,
        package_manager: "hex"
      )
    end
    sig { returns(String) }
    let(:dependency_version) { "2.2.0" }
    sig { returns(String) }
    let(:dependency_name) { "hex/http" }
    sig { returns(T::Array[T::Hash[Symbol, Object]]) }
    let(:requirements) do
      [{
        file: "hex.json",
        requirement: string_req,
        groups: [],
        source: nil
      }]
    end
    sig { returns(String) }
    let(:string_req) { "1.0.0 <= v <= 2.2.0" }
    sig { returns(String) }
    let(:registry_url) { "https://hex.pm/api/packages/#{dependency_name}" }
    # rubocop:enable RSpec/ScatteredLet

    context "when the response is successful" do
      sig { returns(Excon::Response) }
      let(:response) do
        instance_double(
          Excon::Response,
          status: 200,
          body:
                fixture("package_fetch_response", "hex-parser.json")
        )
      end

      before do
        allow(Dependabot::RegistryClient).to receive(:get).and_return(response)
      end

      it "returns an array of package releases" do
        releases = T.must(fetcher.fetch_package_releases)
        expect(releases.size).to eq(160)
        expect(releases.fetch(0).version.to_s).to eq("1.8.0-rc.3")
        expect(releases.fetch(0).released_at.to_s).to eq("2025-05-07 04:40:42 UTC")
        expect(releases.fetch(1).version.to_s).to eq("1.8.0-rc.2")
        expect(releases.fetch(1).released_at.to_s).to eq("2025-04-30 03:58:52 UTC")
      end
    end

    context "when the response is not successful" do
      sig { returns(Excon::Response) }
      let(:response) { instance_double(Excon::Response, status: 404, body: "[]") }

      before do
        allow(Dependabot::RegistryClient).to receive(:get).and_return(response)
      end

      it "returns an empty array" do
        expect(fetcher.fetch_package_releases).to eq([])
      end
    end

    context "when the dependency has a hex package name alias" do
      # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
      sig { returns(Dependabot::Dependency) }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "pulsar",
          version: "2.8.7",
          requirements: [{
            file: "mix.exs",
            requirement: "~> 2.8.7",
            groups: [],
            source: nil
          }],
          package_manager: "hex",
          metadata: { hex_package: "pulsar_elixir" }
        )
      end

      sig { returns(Excon::Response) }
      let(:response) do
        instance_double(
          Excon::Response,
          status: 200,
          body:
                fixture("package_fetch_response", "hex-parser.json")
        )
      end
      # rubocop:enable RSpec/ScatteredLet

      before do
        allow(Dependabot::RegistryClient).to receive(:get).and_return(response)
      end

      it "queries the hex.pm API using the hex package name" do
        fetcher.fetch_package_releases
        expect(Dependabot::RegistryClient).to have_received(:get)
          .with(url: "https://hex.pm/api/packages/pulsar_elixir")
      end
    end

    context "when a later release is malformed" do
      sig { returns(String) }
      let(:registry_body) do
        JSON.generate(
          "meta" => false,
          "releases" => [
            { "version" => "1.0.0", "inserted_at" => "2024-01-01T00:00:00Z",
              "url" => "https://repo.hex.pm/tarballs/pkg-1.0.0.tar" },
            { "version" => "2.0.0", "url" => 42 },
            { "version" => "3.0.0", "url" => "https://repo.hex.pm/tarballs/pkg-3.0.0.tar" }
          ]
        )
      end

      before do
        stub_request(:get, registry_url).to_return(status: 200, body: registry_body)
        allow(Dependabot.logger).to receive(:error)
      end

      it "keeps the valid prefix and logs the consumed field context" do
        releases = T.must(fetcher.fetch_package_releases)

        expect(releases.map { |release| release.version.to_s }).to eq(["1.0.0"])
        expect(Dependabot.logger).to have_received(:error)
          .with(%r{Hex.*hex/http.*releases\[1\].*url.*string})
      end

      it "refetches the complete collection after the response is repaired" do
        expect(T.must(fetcher.fetch_package_releases).map { |release| release.version.to_s }).to eq(["1.0.0"])

        repaired = registry_body.gsub('"url":42', '"url":"https://repo.hex.pm/tarballs/pkg-2.0.0.tar"')
        stub_request(:get, registry_url).to_return(status: 200, body: repaired)

        expect(T.must(fetcher.fetch_package_releases).map { |release| release.version.to_s })
          .to eq(%w(1.0.0 2.0.0 3.0.0))
        WebMock.assert_requested(:get, registry_url, times: 2)
        expect(Dependabot.logger).to have_received(:error).once
      end
    end

    context "with legacy empty release data" do
      before { allow(Dependabot.logger).to receive(:error) }

      it "returns no releases without adding an error log" do
        ["null", "{}", '{"releases":null}', '{"releases":false}', '{"releases":[]}', '{"releases":{}}'].each do |body|
          stub_request(:get, registry_url).to_return(status: 200, body: body)

          expect(fetcher.fetch_package_releases).to eq([])
        end
        expect(Dependabot.logger).not_to have_received(:error)
      end
    end

    context "with legacy constructor inputs and unused source metadata" do
      sig { returns(String) }
      let(:registry_body) do
        JSON.generate(
          "meta" => { "links" => false },
          "releases" => [
            { "version" => 42, "inserted_at" => 42.75 },
            { "version" => "1.0.0", "inserted_at" => false },
            { "version" => "1.0.0", "inserted_at" => "2024-01-01T00:00:00Z",
              "url" => "https://repo.hex.pm/tarballs/pkg-1.0.0.tar" },
            { "version" => "1.0.0" }
          ]
        )
      end

      before do
        stub_request(:get, registry_url).to_return(status: 200, body: registry_body)
        allow(Dependabot.logger).to receive(:error)
      end

      it "preserves order, duplicates and accepted version/time values" do
        releases = T.must(fetcher.fetch_package_releases)

        expect(releases.map { |release| release.version.to_s }).to eq(%w(42 1.0.0 1.0.0 1.0.0))
        expect(releases.fetch(0).released_at&.year).to eq(42)
        expect(releases.fetch(0).url).to be_nil
        expect(releases.fetch(1).released_at).to be_nil
        expect(releases.fetch(2).released_at).to eq(Time.utc(2024, 1, 1))
        expect(releases.fetch(3).released_at).to be_nil
        expect(Dependabot.logger).not_to have_received(:error)
      end
    end

    context "with a non-200 response and malformed body" do
      before do
        stub_request(:get, registry_url).to_return(status: 404, body: '{"invalid":')
        allow(Dependabot.logger).to receive(:error)
      end

      it "does not decode the ignored response body" do
        expect(fetcher.fetch_package_releases).to eq([])
        expect(Dependabot.logger).not_to have_received(:error)
      end
    end
  end
end
