# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/credential"
require "dependabot/dependency"
require "dependabot/hex/metadata_finder"
require "dependabot/hex/version"

RSpec.describe Dependabot::Hex::MetadataFinder do
  extend T::Sig

  sig { returns(Dependabot::Hex::MetadataFinder) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:finder) { described_class.new(dependency: dependency, credentials: []) }

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(String) }
  let(:dependency_name) { "phoenix" }

  sig { returns(T.nilable(T::Hash[Symbol, String])) }
  let(:dependency_source) { nil }

  sig { returns(T::Hash[Symbol, Object]) }
  let(:metadata) { {} }

  sig { returns(Dependabot::Dependency) }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: "1.3.0",
      requirements: [{ file: "mix.exs", requirement: "~> 1.2", groups: [], source: dependency_source }],
      package_manager: "hex",
      metadata: metadata
    )
  end

  sig { returns(String) }
  let(:registry_url) { "https://hex.pm/api/packages/#{metadata[:hex_package] || dependency_name}" }

  sig { returns(Integer) }
  let(:status) { 200 }

  sig { returns(String) }
  let(:registry_body) { '{"meta":{"links":{"GitHub":42}}}' }
  # rubocop:enable RSpec/ScatteredLet

  before do
    stub_request(:get, registry_url).to_return(status: status, body: registry_body)
  end

  it "reports consumed source values with package and field context" do
    expect { finder.source_url }.to raise_error(TypeError, /Hex.*phoenix.*meta\.links\.GitHub.*string/)
  end

  it "refetches repaired source metadata through the same finder" do
    expect { finder.source_url }.to raise_error(TypeError)

    stub_request(:get, registry_url).to_return(
      status: 200,
      body: '{"meta":{"links":{"GitHub":"https://github.com/phoenixframework/phoenix"}}}'
    )

    expect(finder.source_url).to eq("https://github.com/phoenixframework/phoenix")
    WebMock.assert_requested(:get, registry_url, times: 2)
  end

  context "with competing source links" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(String) }
    let(:registry_body) do
      JSON.generate(
        "meta" => {
          "links" => {
            "GitLab" => "https://selected-hex.example.test/org/repo",
            "Gitlab" => 42,
            "Source" => "https://unused-hex.example.test/org/repo",
            "Documentation" => [],
            "GitHub" => false,
            "Github" => nil,
            "github" => "https://first-hex.example.test/org/repo"
          }
        },
        "releases" => [false]
      )
    end

    sig { returns(T::Array[String]) }
    let(:probes) { [] }
    # rubocop:enable RSpec/ScatteredLet

    before do
      stub_request(:get, "https://first-hex.example.test/status").to_return do
        probes << "github"
        { status: 404 }
      end
      stub_request(:get, "https://selected-hex.example.test/status").to_return do
        probes << "gitlab"
        { status: 200, headers: { "X-GitHub-Request-Id" => "test" } }
      end
    end

    it "keeps key priority and stops before later malformed or unused candidates" do
      expect(finder.source_url).to eq("https://selected-hex.example.test/org/repo")
      expect(probes).to eq(%w(github gitlab))
      expect(WebMock).not_to have_requested(:get, "https://unused-hex.example.test/status")
    end
  end

  context "with a package alias" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(String) }
    let(:dependency_name) { "pulsar" }

    sig { returns(T::Hash[Symbol, Object]) }
    let(:metadata) { { hex_package: "pulsar_elixir" } }

    sig { returns(String) }
    let(:registry_body) { '{"meta":{"links":{"Source":"https://github.com/example/pulsar"}}}' }
    # rubocop:enable RSpec/ScatteredLet

    it "uses the alias for requests and caches the parsed source through the finder" do
      2.times { expect(finder.source_url).to eq("https://github.com/example/pulsar") }
      expect(WebMock).to have_requested(:get, "https://hex.pm/api/packages/pulsar_elixir").once
    end
  end

  context "without source links" do
    sig { returns(String) }
    let(:registry_body) { '{"meta":{"links":null},"releases":[false]}' }

    it "caches nil without decoding unrelated release data" do
      2.times { expect(finder.source_url).to be_nil }
      expect(WebMock).to have_requested(:get, registry_url).once
    end
  end

  context "with a git dependency" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(T.nilable(T::Hash[Symbol, String])) }
    let(:dependency_source) { { type: "git", url: "https://github.com/example/phoenix" } }

    sig { returns(String) }
    let(:registry_body) { '{"invalid":' }
    # rubocop:enable RSpec/ScatteredLet

    it "uses the git source without requesting or parsing the registry listing" do
      expect(finder.source_url).to eq("https://github.com/example/phoenix")
      expect(WebMock).not_to have_requested(:get, registry_url)
    end
  end

  context "with a non-200 response" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(Integer) }
    let(:status) { 404 }

    sig { returns(String) }
    let(:registry_body) { '{"meta":{"links":{"GitHub":"https://github.com/phoenixframework/phoenix"}}}' }
    # rubocop:enable RSpec/ScatteredLet

    it "preserves metadata lookup's existing body-decoding policy" do
      expect(finder.source_url).to eq("https://github.com/phoenixframework/phoenix")
    end
  end

  context "with a null listing" do
    sig { returns(String) }
    let(:registry_body) { "null" }

    it "does not turn a malformed consumed root into an absent source" do
      expect { finder.source_url }.to raise_error(TypeError, /Hex.*phoenix.*object/)
    end
  end

  context "with malformed link data" do
    sig { returns(String) }
    let(:registry_body) { '{"meta":{"links":["sentinel-value"]}}' }

    it "reports the consumed object without including its contents" do
      expect { finder.source_url }.to raise_error(TypeError, /Hex.*phoenix.*meta\.links.*object/) do |error|
        expect(error.message).not_to include("sentinel-value")
      end
    end
  end

  context "with malformed JSON" do
    sig { returns(String) }
    let(:registry_body) { '{"meta":' }

    it "retains the JSON parse error" do
      expect { finder.source_url }.to raise_error(JSON::ParserError)
    end
  end
end
