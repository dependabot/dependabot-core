# typed: strict
# frozen_string_literal: true

require "octokit"
require "spec_helper"
require "dependabot/credential"
require "dependabot/dependency"
require "dependabot/composer/metadata_finder"
require_common_spec "metadata_finders/shared_examples_for_metadata_finders"

RSpec.describe Dependabot::Composer::MetadataFinder do
  extend T::Sig

  sig { returns(Dependabot::Composer::MetadataFinder) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:finder) do
    described_class.new(dependency: dependency, credentials: credentials)
  end

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(String) }
  let(:packagist_response) do
    sanitized_name = dependency_name.downcase.gsub("/", "--")
    fixture("packagist_responses", "#{sanitized_name}.json")
  end
  sig { returns(String) }
  let(:packagist_url) { "https://repo.packagist.org/p2/monolog/monolog.json" }
  sig { returns(String) }
  let(:dependency_name) { "monolog/monolog" }
  sig { returns(T::Array[Dependabot::Credential]) }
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
  sig { returns(T::Array[T::Hash[Symbol, Object]]) }
  let(:requirements) do
    [{ file: "composer.json", requirement: "1.*", groups: [], source: nil }]
  end
  sig { returns(Dependabot::Dependency) }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: "1.0",
      requirements: requirements,
      package_manager: "composer"
    )
  end
  # rubocop:enable RSpec/ScatteredLet

  before do
    packagist_url = "https://repo.packagist.org/p2/#{dependency_name.downcase}.json"
    stub_request(:get, packagist_url).to_return(status: 200, body: packagist_response)

    stub_request(:get, "https://example.com/status").to_return(
      status: 200,
      body: "Not GHES",
      headers: {}
    )
  end

  it_behaves_like "a dependency metadata finder"

  describe "#source_url" do
    sig { returns(T.nilable(String)) }
    subject(:source_url) { finder.source_url }

    context "when there is a github link in the packagist response" do
      it { is_expected.to eq("https://github.com/Seldaek/monolog") }

      it "caches the call to packagist" do
        2.times { finder.source_url }
        expect(WebMock).to have_requested(:get, packagist_url).once
      end

      context "when the package name includes capitals" do
        sig { returns(String) }
        let(:dependency_name) { "monolog/MonoLog" }

        it "downcases the dependency name" do
          expect(finder.source_url).to eq("https://github.com/Seldaek/monolog")
          expect(WebMock)
            .to have_requested(
              :get,
              "https://repo.packagist.org/p2/monolog/monolog.json"
            )
        end
      end

      context "when the package listing is for a different package" do
        before do
          sanitized_name = "dependabot/dummy-pkg-a".downcase.gsub("/", "--")
          fixture = fixture("packagist_responses", "#{sanitized_name}.json")
          stub_request(:get, packagist_url)
            .to_return(status: 200, body: fixture)
        end

        it { is_expected.to be_nil }
      end
    end

    context "when there is a bitbucket link in the packagist response" do
      before do
        stub_request(:get, packagist_url)
          .to_return(status: 200, body: packagist_response.gsub!("github.com", "bitbucket.org"))
      end

      it { is_expected.to eq("https://bitbucket.org/Seldaek/monolog") }

      it "caches the call to packagist" do
        2.times { finder.source_url }
        expect(WebMock).to have_requested(:get, packagist_url).once
      end
    end

    context "when there is not a source link in the packagist response" do
      before do
        stub_request(:get, packagist_url)
          .to_return(status: 200, body: packagist_response.gsub!("github.com", "example.com"))
      end

      it { is_expected.to be_nil }

      it "caches the call to packagist" do
        2.times { finder.source_url }
        expect(WebMock).to have_requested(:get, packagist_url).once
      end

      context "when there is a source URL on the dependency" do
        sig { returns(T::Array[T::Hash[Symbol, Object]]) }
        let(:requirements) do
          [{
            file: "composer.json",
            requirement: "1.*",
            groups: [],
            source: {
              "type" => "git",
              "url" => "https://github.com/Seldaek/monolog.git"
            }
          }]
        end

        it { is_expected.to eq("https://github.com/Seldaek/monolog") }

        it "doesn't hit packagist" do
          source_url
          expect(WebMock).not_to have_requested(:get, packagist_url)
        end
      end
    end

    context "when packagist returns an empty array" do
      sig { returns(String) }
      let(:packagist_response) { '{"packages":[]}' }

      it { is_expected.to be_nil }
    end

    context "when the packagist link resolves to a redirect" do
      sig { returns(String) }
      let(:redirect_url) { "https://repo.packagist.org/p2/monolog/Monolog.json" }

      before do
        stub_request(:get, packagist_url)
          .to_return(status: 302, headers: { "Location" => redirect_url })
        stub_request(:get, redirect_url)
          .to_return(status: 200, body: packagist_response)
      end

      it { is_expected.to eq("https://github.com/Seldaek/monolog") }
    end

    context "when the packagist link 404s" do
      before { stub_request(:get, packagist_url).to_return(status: 404) }

      it { is_expected.to be_nil }
    end

    context "when malformed source metadata is repaired" do
      sig { returns(String) }
      let(:packagist_response) { '{"packages":{"monolog/monolog":[{"homepage":42}]}}' }

      it "reports the consumed homepage with package and field context" do
        expect { finder.source_url }.to raise_error(
          TypeError, %r{Packagist.*monolog/monolog.*versions\[0\].*homepage.*string}
        )
      end

      it "refetches after the failed lookup through the same finder" do
        expect { finder.source_url }.to raise_error(TypeError)

        stub_request(:get, packagist_url).to_return(
          status: 200,
          body: '{"packages":{"monolog/monolog":[{"homepage":"https://github.com/Seldaek/monolog"}]}}'
        )

        expect(finder.source_url).to eq("https://github.com/Seldaek/monolog")
        WebMock.assert_requested(:get, packagist_url, times: 2)
      end
    end

    context "when a homepage precedes unused malformed metadata" do
      sig { returns(String) }
      let(:packagist_response) do
        JSON.generate(
          "packages" => {
            "monolog/monolog" => [
              {
                "homepage" => "https://github.com/Seldaek/monolog",
                "source" => { "url" => 42 },
                "version" => false, "time" => [], "dist" => false
              },
              false
            ]
          }
        )
      end

      it "ignores unused fields and stops before later malformed entries" do
        expect(finder.source_url).to eq("https://github.com/Seldaek/monolog")
      end
    end

    context "when a usable homepage has a malformed source object" do
      sig { returns(String) }
      let(:packagist_response) do
        '{"packages":{"monolog/monolog":[{"homepage":"https://github.com/Seldaek/monolog","source":false}]}}'
      end

      it "keeps the existing source-object read ahead of homepage selection" do
        expect { finder.source_url }.to raise_error(TypeError, /versions\[0\].*source.*object/)
      end
    end

    context "when the source URL is consumed" do
      sig { returns(String) }
      let(:packagist_response) { '{"packages":{"monolog/monolog":[{"source":{"url":42}}]}}' }

      it "reports its field context" do
        expect { finder.source_url }.to raise_error(TypeError, /versions\[0\].*source\.url.*string/)
      end
    end

    context "when source candidates require GHES probes" do
      # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
      sig { returns(String) }
      let(:packagist_response) do
        JSON.generate(
          "packages" => {
            "monolog/monolog" => [
              {
                "homepage" => "https://homepage-probe.example.test/org/repo",
                "source" => { "url" => "https://source-probe.example.test/org/repo" }
              },
              { "homepage" => "https://unused-probe.example.test/org/repo" }
            ]
          }
        )
      end

      sig { returns(T::Array[String]) }
      let(:probes) { [] }
      # rubocop:enable RSpec/ScatteredLet

      before do
        stub_request(:get, "https://homepage-probe.example.test/status").to_return do
          probes << "homepage"
          { status: 404 }
        end
        stub_request(:get, "https://source-probe.example.test/status").to_return do
          probes << "source"
          { status: 200, headers: { "X-GitHub-Request-Id" => "test" } }
        end
      end

      it "tries the homepage before the source and stops after the first usable URL" do
        expect(finder.source_url).to eq("https://source-probe.example.test/org/repo")
        expect(probes).to eq(%w(homepage source))
        expect(WebMock).not_to have_requested(:get, "https://unused-probe.example.test/status")
      end
    end

    context "when the response is null" do
      sig { returns(String) }
      let(:packagist_response) { "null" }

      it "caches the absent source through the finder" do
        2.times { expect(finder.source_url).to be_nil }
        expect(WebMock).to have_requested(:get, packagist_url).once
      end
    end

    context "when the selected versions form a map" do
      sig { returns(String) }
      let(:packagist_response) { '{"packages":{"monolog/monolog":{"1.0.0":{"homepage":"https://github.com/org/repo"}}}}' }

      it "does not expand the lookup's supported collection shapes" do
        expect { finder.source_url }.to raise_error(TypeError, /Packagist.*versions.*array/)
      end
    end

    context "when the selected version map is empty" do
      sig { returns(String) }
      let(:packagist_response) { '{"packages":{"monolog/monolog":{}}}' }

      it "preserves the empty collection's absent source" do
        expect(finder.source_url).to be_nil
      end
    end
  end
end
