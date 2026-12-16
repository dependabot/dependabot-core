# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/terraform/package/package_details_fetcher"
require "dependabot/dependency"
require "dependabot/credential"
require "dependabot/git_commit_checker"
require "dependabot/git_tag_with_detail"
require "excon"
RSpec.describe Dependabot::Terraform::Package::PackageDetailsFetcher do
  extend T::Sig

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(Dependabot::Dependency) }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: "github.com/terraform-aws-modules/iam/aws",
      version: "1.0.0",
      package_manager: "terraform",
      requirements: [],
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
  sig { returns(Dependabot::Terraform::Package::PackageDetailsFetcher) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  let(:fetcher) do
    described_class.new(dependency: dependency, credentials: credentials, git_commit_checker: git_commit_checker)
  end
  # rubocop:enable RSpec/ScatteredLet

  describe "#fetch_tag_and_release_date_from_provider" do
    sig { returns(String) }
    let(:response_body) do
      {
        "provider_versions" => [
          { "version" => "v1.0.0", "published_at" => "2023-01-01T00:00:00Z" },
          { "version" => "v0.9.0", "published_at" => "2022-12-01T00:00:00Z" }
        ]
      }.to_json
    end

    before do
      allow(Excon).to receive(:get).and_return(instance_double(Excon::Response, status: 200, body: response_body))
    end

    it "fetches and parses provider release tags and dates since identifier is passed nil" do
      result = fetcher.fetch_tag_and_release_date_from_provider
      expect(result).to be_empty
    end
  end

  describe "#fetch_tag_and_release_date_from_module" do
    sig { returns(String) }
    let(:response_body) do
      {
        "module-versions" => [
          { "version" => "v1.0.0", "published_at" => "2023-01-01T00:00:00Z" },
          { "version" => "v0.9.0", "published_at" => "2022-12-01T00:00:00Z" }
        ]
      }.to_json
    end

    before do
      allow(Excon).to receive(:get).and_return(instance_double(Excon::Response, status: 200, body: response_body))
    end

    it "fetches and parses module release tags and dates since identifier is passed nil" do
      result = fetcher.fetch_tag_and_release_date_from_module
      expect(result).to be_empty
    end
  end

  context "with a registry dependency whose registry returns an unparseable response" do
    sig { returns(Dependabot::Dependency) }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "hashicorp/aws",
        version: "1.0.0",
        package_manager: "terraform",
        requirements: [{
          requirement: "1.0.0",
          groups: [],
          file: "main.tf",
          source: { type: "provider", registry_hostname: "registry.terraform.io", module_identifier: "hashicorp/aws" }
        }]
      )
    end

    before do
      stub_request(:get, "https://registry.terraform.io/v2/providers/hashicorp/aws?include=provider-versions")
        .to_return(status: 200, body: "")
    end

    it "attaches only the registry host to the parse error" do
      expect { fetcher.fetch_tag_and_release_date_from_provider }.to raise_error(JSON::ParserError) do |error|
        context = T.must(Dependabot::ErrorReportContext.build(error: error))
        expect(context).to include("host" => "registry.terraform.io", "http-method" => "GET")
        expect(context.values.join).not_to include("/v2/providers")
      end
    end
  end

  context "with provider JSON:API releases" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(Dependabot::Dependency::ObjectHash) }
    let(:registry_source) do
      { type: "provider", registry_hostname: "registry.terraform.io", module_identifier: "hashicorp/aws" }
    end

    sig { returns(Dependabot::Dependency) }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "hashicorp/aws",
        version: "1.0.0",
        package_manager: "terraform",
        requirements: [{ requirement: "1.0.0", groups: [], file: "main.tf", source: registry_source }]
      )
    end

    sig { returns(String) }
    let(:registry_url) { "https://registry.terraform.io/v2/providers/hashicorp/aws?include=provider-versions" }

    sig { returns(String) }
    let(:response_body) do
      '{"included":[{"type":"provider-versions","attributes":{"version":42,"published-at":"sentinel-date"}}]}'
    end
    # rubocop:enable RSpec/ScatteredLet

    before do
      stub_request(:get, registry_url)
        .with(headers: { "Accept" => "application/vnd.github.v3+json" })
        .to_return(status: 200, body: response_body)
    end

    it "reports consumed tags with record and field context" do
      expect { fetcher.fetch_tag_and_release_date_from_provider }.to raise_error(
        TypeError, /Terraform.*included\[0\].*attributes\.version.*string/
      )
    end

    context "with a non-string registry identifier" do
      sig { returns(Dependabot::Dependency::ObjectHash) }
      let(:registry_source) { { type: "provider", module_identifier: ["sentinel-source-value"] } }

      it "reports the required identifier before HTTP without exposing its value" do
        expect { fetcher.fetch_tag_and_release_date_from_provider }
          .to raise_error(TypeError, /Terraform.*module_identifier.*string/) do |error|
            expect(error.message).not_to include("sentinel-source-value")
          end
        expect(WebMock).not_to have_requested(:get, registry_url)
      end
    end

    context "with matching and unrelated records" do
      sig { returns(String) }
      let(:response_body) do
        JSON.generate(
          "included" => [
            { "type" => "module-versions", "attributes" => false },
            { "type" => false, "attributes" => false },
            { "type" => "provider-versions",
              "attributes" => { "version" => "v10.0.0", "published-at" => "unparsed-date" } },
            { "type" => "provider-versions", "attributes" => { "version" => "v2.0.0" } },
            { "type" => "provider-versions", "attributes" => { "version" => "v2.0.0", "published-at" => "" } }
          ]
        )
      end

      it "selects provider records and keeps lexical ordering, duplicates and raw dates" do
        result = fetcher.fetch_tag_and_release_date_from_provider

        expect(result.map(&:tag)).to eq(%w(v2.0.0 v2.0.0 v10.0.0))
        expect(result.map(&:release_date)).to contain_exactly(nil, "", "unparsed-date")
      end
    end

    context "with empty included data" do
      it "preserves missing and legacy empty collections" do
        ["{}", '{"included":[]}', '{"included":{}}'].each do |body|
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
      let(:registry_url) { "https://registry.terraform.io/v2/providers/HashiCorp/AWS?include=provider-versions" }

      sig { returns(String) }
      let(:response_body) { '{"included":[{"type":"provider-versions","attributes":{"version":"v1.0.0"}}]}' }
      # rubocop:enable RSpec/ScatteredLet

      it "preserves identifier case in the request" do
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
        JSON.generate(
          "included" => [
            { "type" => "provider-versions", "attributes" => { "version" => "v1.0.0" } },
            { "type" => "provider-versions",
              "attributes" => { "version" => "v2.0.0", "published-at" => ["sentinel-date"] } }
          ]
        )
      end

      it "raises without a partial result and refetches after repair" do
        expect { fetcher.fetch_tag_and_release_date_from_provider }
          .to raise_error(TypeError, /included\[1\].*published-at.*string/) do |error|
            expect(error.message).not_to include("sentinel-date")
          end

        repaired = response_body.gsub('["sentinel-date"]', '"unparsed-date"')
        stub_request(:get, registry_url).to_return(status: 200, body: repaired)

        expect(fetcher.fetch_tag_and_release_date_from_provider.map(&:tag)).to eq(%w(v2.0.0 v1.0.0))
        WebMock.assert_requested(:get, registry_url, times: 2)
      end
    end
  end

  context "with module JSON:API releases" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(Dependabot::Dependency) }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "terraform-aws-modules/iam/aws",
        version: "1.0.0",
        package_manager: "terraform",
        requirements: [{
          requirement: "1.0.0", groups: [], file: "main.tf",
          source: { type: "registry", module_identifier: "terraform-aws-modules/iam/aws" }
        }]
      )
    end

    sig { returns(String) }
    let(:registry_url) do
      "https://registry.terraform.io/v2/modules/terraform-aws-modules/iam/aws?include=module-versions"
    end

    sig { returns(String) }
    let(:response_body) do
      JSON.generate(
        "included" => [
          { "type" => "provider-versions", "attributes" => false },
          { "type" => "module-versions", "attributes" => { "version" => "v10.0.0", "published-at" => nil } },
          { "type" => "module-versions", "attributes" => { "version" => "v2.0.0", "published-at" => "raw-date" } }
        ]
      )
    end
    # rubocop:enable RSpec/ScatteredLet

    before do
      stub_request(:get, registry_url)
        .with(headers: { "Accept" => "application/vnd.github.v3+json" })
        .to_return(status: 200, body: response_body)
    end

    it "selects module records without interpreting their dates or tags" do
      result = fetcher.fetch_tag_and_release_date_from_module

      expect(result.map(&:tag)).to eq(%w(v2.0.0 v10.0.0))
      expect(result.map(&:release_date)).to eq(["raw-date", nil])
    end

    context "with invalid JSON" do
      sig { returns(String) }
      let(:response_body) { '{"included":' }

      it "preserves syntax-error classification and host-only HTTP context" do
        expect { fetcher.fetch_tag_and_release_date_from_module }.to raise_error(JSON::ParserError) do |error|
          context = T.must(Dependabot::ErrorReportContext.build(error: error))
          expect(context).to include("host" => "registry.terraform.io", "http-method" => "GET", "http-status" => 200)
          expect(context.values.join).not_to include("/v2/modules")
        end
      end
    end
  end
end
