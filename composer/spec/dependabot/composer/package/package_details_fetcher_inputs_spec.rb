# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/credential"
require "dependabot/dependency_file"
require "dependabot/security_advisory"
require "dependabot/composer/package_manager"
require "dependabot/composer/package/package_details_fetcher"

RSpec.describe Dependabot::Composer::Package::PackageDetailsFetcher do
  extend T::Sig

  sig { returns(Dependabot::Composer::Package::PackageDetailsFetcher) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:fetcher) do
    described_class.new(
      dependency: dependency,
      dependency_files: files,
      credentials: credentials,
      ignored_versions: [],
      security_advisories: []
    )
  end

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(String) }
  let(:manifest_content) { "{}" }

  sig { returns(T.nilable(String)) }
  let(:auth_content) { nil }

  sig { returns(T::Array[Dependabot::Credential]) }
  let(:credentials) { [] }

  sig { returns(T::Array[Dependabot::DependencyFile]) }
  let(:files) do
    result = [
      Dependabot::DependencyFile.new(name: "composer.json", directory: "/project", content: manifest_content)
    ]
    content = auth_content
    result << Dependabot::DependencyFile.new(name: "auth.json", directory: "/project", content: content) if content
    result
  end

  sig { returns(Dependabot::Dependency) }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: "vendor/package",
      version: "1.0.0",
      requirements: [{ file: "composer.json", requirement: "^1.0", groups: [], source: nil }],
      package_manager: "composer"
    )
  end

  sig { returns(String) }
  let(:packagist_url) { "https://repo.packagist.org/p2/vendor/package.json" }

  sig { returns(String) }
  let(:response_body) { '{"packages":{"vendor/package":[{"version":"1.0.0"}]}}' }
  # rubocop:enable RSpec/ScatteredLet

  before do
    stub_request(:get, packagist_url).to_return(status: 200, body: response_body)
  end

  context "with a malformed registry URL" do
    sig { returns(String) }
    let(:manifest_content) { '{"repositories":[{"type":"composer","url":42}]}' }

    it "reports the consumed registry URL with its manifest path" do
      expect { fetcher.fetch }.to raise_error(TypeError, %r{/project/composer\.json.*repositories\[0\].*url.*string})
    end
  end

  context "with mixed repositories and credential sources" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(String) }
    let(:manifest_content) do
      JSON.generate(
        "config" => { "platform" => false },
        "repositories" => [
          nil, false, 42,
          { "type" => "path", "url" => false },
          { "type" => "artifact", "url" => 42 },
          { "type" => "composer", "url" => nil },
          { "type" => "composer", "url" => false },
          { "type" => "composer", "url" => "https://first.example.test/" },
          { "type" => "composer", "url" => "https://first.example.test" },
          { "type" => "composer", "url" => "https://second.example.test" },
          { "packagist.org" => false }
        ]
      )
    end

    sig { returns(String) }
    let(:auth_content) do
      JSON.generate(
        "unused" => false,
        "http-basic" => {
          "first.example.test" => { "username" => "auth-first", "password" => "auth-password" },
          "second.example.test" => { "username" => "auth-second", "password" => "auth-password" }
        }
      )
    end

    sig { returns(T::Array[Dependabot::Credential]) }
    let(:credentials) do
      [
        Dependabot::Credential.new(
          "type" => "composer_repository",
          "registry" => "first.example.test",
          "username" => "supplied",
          "password" => "supplied-password"
        )
      ]
    end

    sig { returns(T::Array[String]) }
    let(:requests) { [] }
    # rubocop:enable RSpec/ScatteredLet

    before do
      stub_request(:get, "https://first.example.test/packages.json")
        .with(basic_auth: %w(supplied supplied-password)).to_return do
          requests << "first"
          { status: 200, body: response_body }
        end
      stub_request(:get, "https://second.example.test/packages.json")
        .with(basic_auth: %w(auth-second auth-password)).to_return do
          requests << "second"
          { status: 200, body: '{"packages":{"vendor/package":[{"version":"2.0.0"}]}}' }
        end
    end

    it "preserves registry order and duplicate requests while preferring supplied credentials" do
      expect(fetcher.fetch.releases.map { |release| release.version.to_s }).to eq(%w(2.0.0 1.0.0))
      expect(requests).to eq(%w(first first second))
      expect(a_request(:get, packagist_url)).not_to have_been_made
    end
  end

  context "with a named repository map" do
    sig { returns(String) }
    let(:manifest_content) do
      '{"repositories":{"private":{"type":"composer","url":42},"packagist.org":false}}'
    end

    it "retains the legacy ignored-map behavior and falls back to Packagist" do
      expect(fetcher.fetch.releases.map { |release| release.version.to_s }).to eq(["1.0.0"])
      expect(a_request(:get, packagist_url)).to have_been_made.once
    end
  end

  context "with a non-boolean Packagist flag" do
    sig { returns(String) }
    let(:manifest_content) { '{"repositories":[{"packagist.org":"false"}]}' }

    it "keeps the default registry enabled" do
      expect(fetcher.fetch.releases.map { |release| release.version.to_s }).to eq(["1.0.0"])
      expect(a_request(:get, packagist_url)).to have_been_made.once
    end
  end

  context "without registry endpoints" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(String) }
    let(:manifest_content) { '{"repositories":[{"packagist.org":false}]}' }

    sig { returns(String) }
    let(:auth_content) { '{"http-basic":' }
    # rubocop:enable RSpec/ScatteredLet

    it "does not decode unused malformed auth" do
      expect(fetcher.fetch.releases).to be_empty
      expect(a_request(:get, packagist_url)).not_to have_been_made
    end
  end

  context "with absent auth fields" do
    sig { returns(String) }
    let(:auth_content) { '{"http-basic":{"repo.packagist.org":{}}}' }

    it "keeps optional credentials absent" do
      expect(fetcher.fetch.releases.map { |release| release.version.to_s }).to eq(["1.0.0"])
      expect(a_request(:get, packagist_url)).to have_been_made.once
    end
  end

  context "with invalid auth JSON" do
    sig { returns(String) }
    let(:auth_content) { '{"http-basic":' }

    it "retains the auth file's parse error" do
      expect { fetcher.fetch }.to raise_error(Dependabot::DependencyFileNotParseable, %r{/project/auth\.json})
      expect(a_request(:get, packagist_url)).not_to have_been_made
    end
  end

  context "with a null repository collection" do
    sig { returns(String) }
    let(:manifest_content) { '{"repositories":null}' }

    it "reports the consumed collection with its manifest path" do
      expect { fetcher.fetch }.to raise_error(TypeError, %r{/project/composer\.json.*repositories.*array})
    end
  end

  context "with malformed auth for an unmatched registry" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(String) }
    let(:auth_content) do
      '{"http-basic":{"unmatched.example.test":{"username":["sentinel-user"],"password":"sentinel-password"}}}'
    end

    sig { returns(T::Array[Dependabot::Credential]) }
    let(:credentials) do
      [
        Dependabot::Credential.new(
          "type" => "composer_repository",
          "registry" => "repo.packagist.org",
          "username" => "supplied",
          "password" => "test-password"
        )
      ]
    end
    # rubocop:enable RSpec/ScatteredLet

    it "reports malformed auth before selecting supplied credentials without exposing its values" do
      expect { fetcher.fetch }.to raise_error(
        TypeError, %r{/project/auth\.json.*http-basic.*username.*string}
      ) do |error|
        expect(error.message).not_to include("sentinel-user", "sentinel-password")
      end
      expect(a_request(:get, packagist_url)).not_to have_been_made
    end
  end
end
