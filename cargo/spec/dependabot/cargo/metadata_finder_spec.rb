# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/cargo/metadata_finder"
require_common_spec "metadata_finders/shared_examples_for_metadata_finders"
require_common_spec "metadata_finders/shared_examples_for_package_metadata_sources"

RSpec.describe Dependabot::Cargo::MetadataFinder do
  subject(:finder) do
    described_class.new(dependency: dependency, credentials: credentials)
  end

  let(:dependency_source) { nil }
  let(:dependency_name) { "bitflags" }
  let(:credentials) do
    [{
      "type" => "git_source",
      "host" => "github.com",
      "username" => "x-access-token",
      "password" => "token"
    }]
  end
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: "1.3.0",
      requirements: [{
        file: "Cargo.toml",
        requirement: "~1.3.0",
        groups: [],
        source: dependency_source
      }],
      package_manager: "cargo"
    )
  end

  before do
    stub_request(:get, "https://example.com/status").to_return(
      status: 200,
      body: "Not GHES",
      headers: {}
    )
  end

  it_behaves_like "a dependency metadata finder"

  describe "#source_url" do
    subject(:source_url) { finder.source_url }

    let(:crates_url) { "https://crates.io/api/v1/crates/bitflags?include=" }
    let(:crates_response) do
      fixture("crates_io_responses", crates_fixture_name)
    end
    let(:crates_fixture_name) { "bitflags.json" }

    before do
      stub_request(:get, crates_url)
        .to_return(
          status: 200,
          body: crates_response
        )
    end

    context "when there is a github link in the crates.io response" do
      let(:crates_fixture_name) { "bitflags.json" }

      it { is_expected.to eq("https://github.com/rust-lang-nursery/bitflags") }

      it "caches the call to crates.io" do
        2.times { source_url }
        expect(WebMock).to have_requested(:get, crates_url).once
      end
    end

    context "when crates.io returns an unparseable response" do
      before do
        stub_request(:get, crates_url).to_return(status: 502, body: "Bad Gateway")
      end

      it "attaches only the registry host to the parse error" do
        expect { source_url }.to raise_error(JSON::ParserError) do |error|
          context = T.must(Dependabot::ErrorReportContext.build(error: error))
          expect(context).to include("host" => "crates.io", "http-status" => 502)
          expect(context.values.join).not_to include("bitflags")
        end
      end
    end

    context "when there is no recognised source link in the response" do
      let(:crates_response) do
        fixture("crates_io_responses", crates_fixture_name).gsub!("github.com", "example.com")
      end

      it { is_expected.to be_nil }

      it "caches the call to crates.io" do
        2.times { source_url }
        expect(WebMock).to have_requested(:get, crates_url).once
      end
    end

    context "when the crates.io link resolves to a redirect" do
      let(:redirect_url) { "https://crates.io/api/v1/crates/Bitflags?include=" }
      let(:crates_fixture_name) { "bitflags.json" }

      before do
        stub_request(:get, crates_url)
          .to_return(status: 302, headers: { "Location" => redirect_url })
        stub_request(:get, redirect_url)
          .to_return(status: 200, body: crates_response)
      end

      it { is_expected.to eq("https://github.com/rust-lang-nursery/bitflags") }
    end

    context "when dealing with a git source" do
      let(:crates_response) { nil }
      let(:dependency_source) do
        { type: "git", url: "https://github.com/my_fork/bitflags" }
      end

      it { is_expected.to eq("https://github.com/my_fork/bitflags") }

      context "when it doesn't match a supported source" do
        let(:dependency_source) do
          { type: "git", url: "https://example.com/my_fork/bitflags" }
        end

        it { is_expected.to be_nil }
      end
    end

    context "when the source uses string keys (deserialised from a job)" do
      let(:private_index) { "https://private.example.com/index" }
      let(:private_url) { "#{private_index}/bi/tf/bitflags" }
      let(:dependency_source) do
        { "type" => "registry", "name" => "private-reg", "index" => private_index }
      end

      before do
        stub_request(:get, private_url)
          .to_return(status: 200, body: fixture("crates_io_responses", "bitflags.json"))
      end

      it "reads the string index key and queries the private registry" do
        expect(source_url).to eq("https://github.com/rust-lang-nursery/bitflags")
        expect(WebMock).to have_requested(:get, private_url)
        expect(WebMock).not_to have_requested(:get, crates_url)
      end
    end
  end

  it_behaves_like "a metadata finder with package metadata and manifest sources",
                  package_manager: "cargo",
                  package_metadata_source: nil,
                  manifest_source: {
                    type: "git",
                    url: "https://github.com/example-org/example-package",
                    branch: nil,
                    ref: "main"
                  }
end
