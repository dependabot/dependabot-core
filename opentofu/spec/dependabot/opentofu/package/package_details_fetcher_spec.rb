# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/opentofu/package/package_details_fetcher"
require "dependabot/dependency"
require "dependabot/credential"
require "dependabot/git_commit_checker"
require "dependabot/git_tag_with_detail"
require "excon"
RSpec.describe Dependabot::Opentofu::Package::PackageDetailsFetcher do
  extend T::Sig

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(Dependabot::Dependency) }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: "github.com/integrations/terraform-provider-github",
      version: "1.0.0",
      package_manager: "opentofu",
      requirements: [{
        requirement: "~> 6.6.0",
        groups: [],
        file: "main.tf",
        source: {
          type: "registry",
          registry_hostname: "registry.opentofu.org",
          module_identifier: "hashicorp/aws"
        }
      }],
      previous_requirements: []
    )
  end

  sig { returns(T::Array[Dependabot::Credential]) }
  let(:credentials) do
    [
      Dependabot::Credential.new(
        type: "git_source",
        host: "github.com",
        username: "test-user",
        password: "test-password"
      )
    ]
  end
  sig { returns(Dependabot::GitCommitChecker) }
  let(:git_commit_checker) do
    Dependabot::GitCommitChecker.new(
      dependency: dependency,
      credentials: credentials,
      ignored_versions: [],
      raise_on_ignored: false,
      consider_version_branches_pinned: true
    )
  end
  sig { returns(Dependabot::Opentofu::Package::PackageDetailsFetcher) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  let(:fetcher) do
    described_class.new(dependency: dependency, credentials: credentials, git_commit_checker: git_commit_checker)
  end
  # rubocop:enable RSpec/ScatteredLet

  describe "#fetch_tag_and_release_date" do
    it "fetches and parses release tags and dates", :vcr do
      result = fetcher.fetch_tag_and_release_date
      expect(result).to include(
        an_object_having_attributes(tag: "v6.5.0", release_date: "2025-01-17T01:19:11Z")
      )
    end
  end

  describe "#fetch_tag_and_release_date_from_provider" do
    it "fetches and parses provider release tags and dates", :vcr do
      result = fetcher.fetch_tag_and_release_date_from_provider
      expect(result).to include(
        an_object_having_attributes(tag: "v6.9.0", release_date: "2025-08-14T17:01:10Z")
      )
    end
  end

  describe "#fetch_tag_and_release_date_from_module" do
    # Create a new dependency for the module test since the dependency
    # on the class is not a module
    sig { returns(Dependabot::Dependency) }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "github.com/integrations/terraform-provider-github",
        version: "1.0.0",
        package_manager: "opentofu",
        requirements: [{
          requirement: "~> 6.6.0",
          groups: [],
          file: "main.tf",
          source: {
            type: "registry",
            registry_hostname: "registry.opentofu.org",
            module_identifier: "terraform-aws-modules/rds/aws"
          }
        }],
        previous_requirements: []
      )
    end

    it "fetches and parses module release tags and dates", :vcr do
      result = fetcher.fetch_tag_and_release_date_from_module
      expect(result).to include(
        an_object_having_attributes(tag: "v6.12.0", release_date: "2025-04-21T23:05:43Z")
      )
    end
  end

  context "with provider registry releases" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(Dependabot::Dependency::ObjectHash) }
    let(:registry_source) { { type: "provider", module_identifier: "hashicorp/aws" } }

    sig { returns(Dependabot::Dependency) }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "hashicorp/aws",
        version: "1.0.0",
        package_manager: "opentofu",
        requirements: [{ requirement: "1.0.0", groups: [], file: "main.tf", source: registry_source }]
      )
    end

    sig { returns(String) }
    let(:registry_url) { "https://api.opentofu.org/registry/docs/providers/hashicorp/aws/index.json" }

    sig { returns(String) }
    let(:response_body) { '{"versions":[{"id":42,"published":"sentinel-date"}]}' }
    # rubocop:enable RSpec/ScatteredLet

    before do
      stub_request(:get, registry_url)
        .with(headers: { "Accept" => "application/vnd.github.v3+json" })
        .to_return(status: 200, body: response_body)
    end

    it "reports consumed tags with record and field context" do
      expect { fetcher.fetch_tag_and_release_date_from_provider }.to raise_error(
        TypeError, /OpenTofu.*versions\[0\].*id.*string/
      )
    end

    context "with a non-string registry identifier" do
      sig { returns(Dependabot::Dependency::ObjectHash) }
      let(:registry_source) { { type: "provider", module_identifier: ["sentinel-source-value"] } }

      it "reports the required identifier before HTTP without exposing its value" do
        expect { fetcher.fetch_tag_and_release_date_from_provider }
          .to raise_error(TypeError, /OpenTofu.*module_identifier.*string/) do |error|
            expect(error.message).not_to include("sentinel-source-value")
          end
        expect(WebMock).not_to have_requested(:get, registry_url)
      end
    end

    context "with string tags and optional dates" do
      sig { returns(String) }
      let(:response_body) do
        JSON.generate(
          "unused" => false,
          "versions" => [
            { "id" => "v10.0.0", "published" => "unparsed-date" },
            { "id" => "v2.0.0", "unused" => false },
            { "id" => "v2.0.0", "published" => "" }
          ]
        )
      end

      it "keeps lexical order, duplicate tags and raw nullable dates" do
        result = fetcher.fetch_tag_and_release_date_from_provider

        expect(result.map(&:tag)).to eq(%w(v2.0.0 v2.0.0 v10.0.0))
        expect(result.map(&:release_date)).to contain_exactly("unparsed-date", nil, "")
      end
    end

    context "with non-array provider versions" do
      it "preserves the provider's permissive empty result" do
        ["{}", '{"versions":null}', '{"versions":false}', '{"versions":[]}', '{"versions":{}}',
         '{"versions":{"id":"ignored"}}', '{"versions":"ignored"}'].each do |body|
          stub_request(:get, registry_url).to_return(status: 200, body: body)

          expect(fetcher.fetch_tag_and_release_date_from_provider).to eq([])
        end
      end
    end

    context "with a mixed-case identifier" do
      # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
      sig { returns(Dependabot::Dependency::ObjectHash) }
      let(:registry_source) { { type: "provider", module_identifier: "HashiCorp/AWS" } }

      sig { returns(String) }
      let(:registry_url) { "https://api.opentofu.org/registry/docs/providers/HashiCorp/AWS/index.json" }

      sig { returns(String) }
      let(:response_body) { '{"versions":[{"id":"v1.0.0"}]}' }
      # rubocop:enable RSpec/ScatteredLet

      it "preserves case in the registry request" do
        expect(fetcher.fetch_tag_and_release_date_from_provider.map(&:tag)).to eq(["v1.0.0"])
        expect(WebMock).to have_requested(:get, registry_url).once
      end
    end

    context "with an ineligible source" do
      sig { returns(Dependabot::Dependency::ObjectHash) }
      let(:registry_source) { { type: "path", module_identifier: ["ignored-value"] } }

      it "does not inspect its identifier or request release metadata" do
        expect(fetcher.fetch_tag_and_release_date_from_provider).to eq([])
        expect(WebMock).not_to have_requested(:get, registry_url)
      end
    end

    context "without the required identifier" do
      sig { returns(Dependabot::Dependency::ObjectHash) }
      let(:registry_source) { { type: "provider" } }

      it "preserves the missing-key failure before HTTP" do
        expect { fetcher.fetch_tag_and_release_date_from_provider }.to raise_error(KeyError, /module_identifier/)
        expect(WebMock).not_to have_requested(:get, registry_url)
      end
    end

    context "without a source" do
      sig { returns(Dependabot::Dependency) }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "hashicorp/aws", version: "1.0.0", package_manager: "opentofu", requirements: []
        )
      end

      it "returns no registry releases without a request" do
        expect(fetcher.fetch_tag_and_release_date_from_provider).to eq([])
        expect(WebMock).not_to have_requested(:get, registry_url)
      end
    end

    context "with a non-200 response" do
      before do
        stub_request(:get, registry_url).to_return(status: 404, body: '{"invalid":')
        allow(Dependabot.logger).to receive(:error)
      end

      it "logs the failure and leaves the body undecoded" do
        expect(fetcher.fetch_tag_and_release_date_from_provider).to eq([])
        expect(Dependabot.logger).to have_received(:error).once
      end
    end

    context "with a malformed date after a valid record" do
      sig { returns(String) }
      let(:response_body) do
        '{"versions":[{"id":"v1.0.0"},{"id":"v2.0.0","published":["sentinel-date"]}]}'
      end

      it "raises without a partial result and refetches after repair" do
        expect { fetcher.fetch_tag_and_release_date_from_provider }
          .to raise_error(TypeError, /versions\[1\].*published.*string/) do |error|
            expect(error.message).not_to include("sentinel-date")
          end

        repaired = response_body.gsub('["sentinel-date"]', '"unparsed-date"')
        stub_request(:get, registry_url).to_return(status: 200, body: repaired)

        expect(fetcher.fetch_tag_and_release_date_from_provider.map(&:tag)).to eq(%w(v2.0.0 v1.0.0))
        WebMock.assert_requested(:get, registry_url, times: 2)
      end
    end
  end

  context "with module registry releases" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(Dependabot::Dependency) }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "terraform-aws-modules/rds/aws",
        version: "1.0.0",
        package_manager: "opentofu",
        requirements: [{
          requirement: "1.0.0", groups: [], file: "main.tf",
          source: { type: "registry", module_identifier: "terraform-aws-modules/rds/aws" }
        }]
      )
    end

    sig { returns(String) }
    let(:registry_url) { "https://api.opentofu.org/registry/docs/modules/terraform-aws-modules/rds/aws/index.json" }

    sig { returns(String) }
    let(:response_body) do
      '{"versions":[{"id":"v10.0.0"},{"id":"v2.0.0","published":"raw-date"}],"unused":false}'
    end
    # rubocop:enable RSpec/ScatteredLet

    before do
      stub_request(:get, registry_url)
        .with(headers: { "Accept" => "application/vnd.github.v3+json" })
        .to_return(status: 200, body: response_body)
    end

    it "keeps module tags and dates as ordered string facts" do
      result = fetcher.fetch_tag_and_release_date_from_module

      expect(result.map(&:tag)).to eq(%w(v2.0.0 v10.0.0))
      expect(result.map(&:release_date)).to eq(["raw-date", nil])
    end

    context "with malformed non-array module versions" do
      it "does not adopt the provider fallback for consumed collection errors" do
        ['{"versions":null}', '{"versions":false}', '{"versions":{"id":"invalid"}}',
         '{"versions":"invalid"}'].each do |body|
          stub_request(:get, registry_url).to_return(status: 200, body: body)

          expect { fetcher.fetch_tag_and_release_date_from_module }
            .to raise_error(TypeError, /OpenTofu.*module.*versions.*array/)
        end
      end
    end

    context "with empty module versions" do
      it "preserves missing and legacy empty collections" do
        ["{}", '{"versions":[]}', '{"versions":{}}'].each do |body|
          stub_request(:get, registry_url).to_return(status: 200, body: body)

          expect(fetcher.fetch_tag_and_release_date_from_module).to eq([])
        end
      end
    end

    context "with invalid JSON" do
      sig { returns(String) }
      let(:response_body) { '{"versions":' }

      it "preserves the JSON syntax-error classification" do
        expect { fetcher.fetch_tag_and_release_date_from_module }.to raise_error(JSON::ParserError)
      end
    end
  end
end
