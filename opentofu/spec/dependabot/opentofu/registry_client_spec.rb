# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/opentofu/registry_client"

RSpec.describe Dependabot::Opentofu::RegistryClient do
  extend T::Sig

  sig { returns(Dependabot::Opentofu::RegistryClient) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:client) { described_class.new }

  sig { returns(Dependabot::Dependency) }
  let(:module_dependency) do
    Dependabot::Dependency.new(
      name: "hashicorp/consul/aws",
      version: "0.9.3",
      package_manager: "opentofu",
      previous_version: "0.1.0",
      requirements: [{
        requirement: "0.3.8",
        groups: [],
        file: "main.tf",
        source: {
          type: "registry",
          registry_hostname: "registry.opentofu.org",
          module_identifier: "hashicorp/consul/aws"
        }
      }],
      previous_requirements: [{
        requirement: "0.1.0",
        groups: [],
        file: "main.tf",
        source: {
          type: "registry",
          registry_hostname: "registry.opentofu.org",
          module_identifier: "hashicorp/consul/aws"
        }
      }]
    )
  end

  it "fetches provider versions", :vcr do
    response = client.all_provider_versions(identifier: "hashicorp/aws")
    expect(response.max).to eq(Gem::Version.new("3.42.0"))
  end

  it "fetches provider versions from a custom registry" do
    hostname = "registry.example.org"
    stub_request(:get, "https://#{hostname}/.well-known/terraform.json").and_return(
      status: 200,
      body: {
        "modules.v1": "/v1/modules/",
        "providers.v1": "/v1/providers/"
      }.to_json
    )
    stub_request(:get, "https://#{hostname}/v1/providers/hashicorp/aws/versions").and_return(
      status: 200,
      body: {
        id: "hashicorp/aws",
        versions: [{ version: "3.42.0" }, { version: "3.41.0" }]
      }.to_json
    )
    client = described_class.new(hostname: hostname)
    response = client.all_provider_versions(identifier: "hashicorp/aws")
    expect(response).to contain_exactly(Gem::Version.new("3.42.0"), Gem::Version.new("3.41.0"))
  end

  describe "#all_provider_versions" do
    sig { returns(String) }
    let(:versions_url) { "https://registry.opentofu.org/v1/providers/hashicorp/aws/versions" }

    before do
      stub_request(:get, "https://registry.opentofu.org/.well-known/terraform.json")
        .and_return(body: { "providers.v1": "/v1/providers/" }.to_json)
    end

    it "rejects malformed provider version values with field context" do
      [{ private: "raw-version-value" }, false, 1.25, ["raw-version-value"]].each do |version|
        stub_request(:get, versions_url).and_return(
          body: { versions: [{ version: "1.0.0" }, { version: version }] }.to_json
        )

        expect { client.all_provider_versions(identifier: "hashicorp/aws") }
          .to raise_error(TypeError, /provider.*versions\[1\]\.version.*string, integer, or null/i) do |error|
            expect(error.message).not_to include("raw-version-value")
          end
      end
    end

    it "preserves integer versions, original text, order and duplicates" do
      stub_request(:get, versions_url).and_return(
        body: {
          versions: [
            { version: "v1.2.3+backport-1", protocols: false },
            { version: 2 },
            { version: " 0.9.0 " },
            { version: "v1.2.3+backport-1" }
          ]
        }.to_json
      )

      expect(client.all_provider_versions(identifier: "hashicorp/aws").map(&:to_s))
        .to eq(["v1.2.3+backport-1", "2", " 0.9.0 ", "v1.2.3+backport-1"])
    end

    it "preserves empty array and object version collections" do
      stub_request(:get, versions_url).and_return(
        { body: { versions: [] }.to_json },
        { body: { versions: {} }.to_json }
      )

      2.times { expect(client.all_provider_versions(identifier: "hashicorp/aws")).to eq([]) }
    end

    it "rejects malformed version collections without treating them as empty" do
      [nil, "invalid", { first: { version: "1.0.0" } }].each do |versions|
        stub_request(:get, versions_url).and_return(body: { versions: versions }.to_json)

        expect { client.all_provider_versions(identifier: "hashicorp/aws") }
          .to raise_error(TypeError, /provider.*versions must be an array/i)
      end
    end

    it "identifies non-object provider responses and version entries" do
      {
        "[]" => /provider versions response must be an object/i,
        '{"versions":["invalid"]}' => /provider.*versions\[0\] must be an object/i
      }.each do |body, message|
        stub_request(:get, versions_url).and_return(body: body)

        expect { client.all_provider_versions(identifier: "hashicorp/aws") }.to raise_error(TypeError, message)
      end
    end

    it "preserves missing-field errors" do
      stub_request(:get, versions_url).and_return(
        { body: "{}" },
        { body: { versions: [{}] }.to_json }
      )

      2.times { expect { client.all_provider_versions(identifier: "hashicorp/aws") }.to raise_error(KeyError) }
    end

    it "preserves version-construction errors before reading later entries" do
      [nil, "", "invalid"].each do |version|
        stub_request(:get, versions_url).and_return(
          body: { versions: [{ version: version }, { version: false }] }.to_json
        )

        expect { client.all_provider_versions(identifier: "hashicorp/aws") }
          .to raise_error(ArgumentError, /Malformed version number string/)
      end
    end

    it "preserves JSON errors for invalid and empty bodies" do
      stub_request(:get, versions_url).and_return({ body: "{" }, { body: "" })

      2.times { expect { client.all_provider_versions(identifier: "hashicorp/aws") }.to raise_error(JSON::ParserError) }
    end
  end

  it "raises an error when the registry does not support the provider API" do
    hostname = "registry.example.org"
    stub_request(:get, "https://#{hostname}/.well-known/terraform.json").and_return(
      status: 200,
      body: { "modules.v1": "/v1/modules/" }.to_json
    )
    client = described_class.new(hostname: hostname)

    expect do
      client.all_provider_versions(identifier: "hashicorp/aws")
    end.to raise_error(Dependabot::DependabotError, /does not support required service/)
  end

  it "raises an error when the host does not support the service discovery protocol" do
    hostname = "registry.example.org"
    stub_request(:get, "https://#{hostname}/.well-known/terraform.json").and_return(status: 404)
    client = described_class.new(hostname: hostname)

    expect { client.all_provider_versions(identifier: "hashicorp/aws") }
      .to raise_error(Dependabot::RegistryError, /does not support service discovery/)
  end

  it "raises an error when the registry returns a 500 error" do
    hostname = "registry.example.org"
    stub_request(:get, "https://#{hostname}/.well-known/terraform.json").and_return(status: 500)
    client = described_class.new(hostname: hostname)

    expect { client.all_provider_versions(identifier: "hashicorp/aws") }
      .to raise_error(Dependabot::RegistryError, /currently unavailable/)
  end

  it "fetches provider versions form a custom registry secured by a token" do
    hostname = "registry.example.org"
    token = SecureRandom.hex(16)
    credentials = [Dependabot::Credential.new({ "type" => "opentofu_registry", "host" => hostname, "token" => token })]

    stub_request(:get, "https://#{hostname}/.well-known/terraform.json").and_return(
      body: {
        "modules.v1": "/v1/modules/",
        "providers.v1": "/v1/providers/"
      }.to_json
    )
    stub_request(:get, "https://#{hostname}/v1/providers/x/y/versions")
      .and_return(body: { id: "x/y", versions: [{ version: "0.1.0" }] }.to_json)
    client = described_class.new(hostname: hostname, credentials: credentials)

    expect(client.all_provider_versions(identifier: "x/y")).to contain_exactly(Gem::Version.new("0.1.0"))
    expect(WebMock).to have_requested(:get, "https://#{hostname}/v1/providers/x/y/versions")
      .with(headers: { "Authorization" => "Bearer #{token}" })
  end

  it "also accepts terraform_registry credentials so existing configs keep working" do
    hostname = "registry.example.org"
    token = SecureRandom.hex(16)
    credentials = [Dependabot::Credential.new({ "type" => "terraform_registry", "host" => hostname, "token" => token })]

    stub_request(:get, "https://#{hostname}/.well-known/terraform.json").and_return(
      body: {
        "modules.v1": "/v1/modules/",
        "providers.v1": "/v1/providers/"
      }.to_json
    )
    stub_request(:get, "https://#{hostname}/v1/providers/x/y/versions")
      .and_return(body: { id: "x/y", versions: [{ version: "0.1.0" }] }.to_json)
    client = described_class.new(hostname: hostname, credentials: credentials)

    expect(client.all_provider_versions(identifier: "x/y")).to contain_exactly(Gem::Version.new("0.1.0"))
    expect(WebMock).to have_requested(:get, "https://#{hostname}/v1/providers/x/y/versions")
      .with(headers: { "Authorization" => "Bearer #{token}" })
  end

  it "fetches module versions", :vcr do
    response = client.all_module_versions(identifier: "hashicorp/consul/aws")
    expect(response.max).to eq(Gem::Version.new("0.10.1"))
  end

  it "fetches module versions from a custom registry" do
    hostname = "registry.opentofu.org"
    stub_request(:get, "https://#{hostname}/.well-known/terraform.json")
      .and_return(status: 200,
                  body: {
                    "modules.v1": "/api/registry/v1/modules/",
                    "motd.v1": "/api/terraform/motd",
                    "state.v2": "/api/v2/",
                    "tfe.v2": "/api/v2/",
                    "tfe.v2.1": "/api/v2/",
                    "tfe.v2.2": "/api/v2/",
                    "versions.v1": "https://checkpoint-api.hashicorp.com/v1/versions/"
                  }.to_json)
    stub_request(:get, "https://#{hostname}/api/registry/v1/modules/hashicorp/consul/aws/versions")
      .and_return(status: 200,
                  body: {
                    modules: [
                      {
                        source: "hashicorp/consul/aws",
                        versions: [{ version: "0.1.0" }, { version: "0.2.0" }]
                      }
                    ]
                  }.to_json)
    client = described_class.new(hostname: hostname)
    response = client.all_module_versions(identifier: "hashicorp/consul/aws")
    expect(response).to contain_exactly(Gem::Version.new("0.1.0"), Gem::Version.new("0.2.0"))
  end

  describe "#all_module_versions" do
    sig { returns(String) }
    let(:versions_url) { "https://registry.opentofu.org/v1/modules/hashicorp/consul/aws/versions" }

    before do
      stub_request(:get, "https://registry.opentofu.org/.well-known/terraform.json")
        .and_return(body: { "modules.v1": "/v1/modules/" }.to_json)
    end

    it "rejects a missing first module with response context" do
      [[], nil, {}].each do |modules|
        stub_request(:get, versions_url).and_return(body: { modules: modules }.to_json)

        expect { client.all_module_versions(identifier: "hashicorp/consul/aws") }
          .to raise_error(TypeError, /module.*modules must be a non-empty array/i)
      end
    end

    it "uses only the first module and leaves unrelated metadata opaque" do
      stub_request(:get, versions_url).and_return(
        body: {
          modules: [
            { source: false, versions: [{ version: "v1.2.3+backport-1", submodules: false }, { version: 2 }] },
            nil,
            { versions: [{ version: false }] }
          ]
        }.to_json
      )

      expect(client.all_module_versions(identifier: "hashicorp/consul/aws").map(&:to_s))
        .to eq(["v1.2.3+backport-1", "2"])
    end

    it "identifies malformed first modules and nested version values" do
      {
        '{"modules":[null]}' => /modules\[0\] must be an object/i,
        '{"modules":[{"versions":[{"version":false}]}]}' => /modules\[0\]\.versions\[0\]\.version.*string/i
      }.each do |body, message|
        stub_request(:get, versions_url).and_return(body: body)

        expect { client.all_module_versions(identifier: "hashicorp/consul/aws") }.to raise_error(TypeError, message)
      end
    end

    it "preserves empty version collections in an existing first module" do
      stub_request(:get, versions_url).and_return(
        { body: { modules: [{ versions: [] }] }.to_json },
        { body: { modules: [{ versions: {} }] }.to_json }
      )

      2.times { expect(client.all_module_versions(identifier: "hashicorp/consul/aws")).to eq([]) }
    end

    it "preserves required-field errors in module responses" do
      stub_request(:get, versions_url).and_return(
        { body: "{}" },
        { body: { modules: [{}] }.to_json },
        { body: { modules: [{ versions: [{}] }] }.to_json }
      )

      3.times { expect { client.all_module_versions(identifier: "hashicorp/consul/aws") }.to raise_error(KeyError) }
    end
  end

  it "raises an error when it cannot find the dependency", :vcr do
    expect do
      client.all_module_versions(identifier: "does/not/exist")
    end.to raise_error(/Response from registry was 404/)
  end

  it "fetches the source for a module dependency", :vcr do
    source = client.source(dependency: module_dependency)

    expect(source).to be_a Dependabot::Source
    expect(T.must(source).url).to eq("https://github.com/hashicorp/terraform-aws-consul")
  end

  it "handles a relative X-OpenTofu-Get header without a type error" do
    download_url = "https://api.opentofu.org/registry/docs/modules/hashicorp/consul/aws/0.9.3/download"
    stub_request(:get, download_url).and_return(
      status: 204,
      headers: { "X-OpenTofu-Get" => "/registry/docs/modules/hashicorp/consul/aws/0.9.3/download.zip" }
    )
    dependency = Dependabot::Dependency.new(
      name: "hashicorp/consul/aws",
      version: "0.9.3",
      package_manager: "opentofu",
      requirements: [{
        requirement: "0.9.3",
        groups: [],
        file: "main.tf",
        source: {
          type: "registry",
          registry_hostname: "registry.opentofu.org",
          module_identifier: "hashicorp/consul/aws"
        }
      }]
    )

    expect { client.source(dependency: dependency) }.not_to raise_error
  end

  it "fetches the source for a provider dependency", :vcr do
    source = client.source(dependency: module_dependency)

    expect(source).to be_a Dependabot::Source
    expect(T.must(source).url).to eq("https://github.com/hashicorp/terraform-aws-consul")
  end

  it "handles sources that can't be found", :vcr do
    provider_dependency = Dependabot::Dependency.new(
      name: "dependabot/package",
      version: "0.9.3",
      package_manager: "opentofu",
      previous_version: "0.1.0",
      requirements: [{
        requirement: "0.3.8",
        groups: [],
        file: "main.tf",
        source: {
          type: "registry",
          registry_hostname: "registry.dependabot.com",
          module_identifier: "dependabot/package"
        }
      }],
      previous_requirements: [{
        requirement: "0.1.0",
        groups: [],
        file: "main.tf",
        source: {
          type: "registry",
          registry_hostname: "registry.dependabot.com",
          module_identifier: "dependabot/package"
        }
      }]
    )

    source = client.source(dependency: provider_dependency)
    expect(source).to be_nil
  end

  it "fetches the source for a provider from a custom registry", :vcr do
    hostname = "terraform.example.org"
    client = described_class.new(hostname: hostname)
    source = client.source(
      dependency: Dependabot::Dependency.new(
        name: "hashicorp/ciscoasa",
        version: "1.2.0",
        package_manager: "opentofu",
        requirements: [{
          requirement: "~> 1.2",
          groups: [],
          file: "main.tf",
          source: {
            type: "provider",
            registry_hostname: hostname,
            module_identifier: "hashicorp/ciscoasa"
          }
        }]
      )
    )

    expect(source).to be_a Dependabot::Source
    expect(T.must(source).url).to eq("https://github.com/hashicorp/terraform-provider-ciscoasa")
  end

  context "with a custom hostname" do
    sig { returns(Dependabot::Opentofu::RegistryClient) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
    subject(:client) { described_class.new(hostname: hostname) }

    sig { returns(String) }
    let(:hostname) { "registry.example.org" }

    it "raises helpful error when request is not authenticated", :vcr do
      stub_request(:get, "https://#{hostname}/.well-known/terraform.json").and_return(status: 401)

      expect do
        client.all_module_versions(identifier: "corp/package")
      end.to raise_error(Dependabot::PrivateSourceAuthenticationFailure)
    end
  end

  describe "#all_provider_package_hashes" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(String) }
    let(:metadata_url) { "https://registry.opentofu.org/.well-known/terraform.json" }
    sig { returns(String) }
    let(:download_url) { "https://registry.opentofu.org/v1/providers/hashicorp/aws/3.42.0/download/linux/amd64" }
    # rubocop:enable RSpec/ScatteredLet

    before do
      stub_request(:get, metadata_url).and_return(
        status: 200,
        body: {
          "modules.v1": "/v1/modules/",
          "providers.v1": "/v1/providers/"
        }.to_json
      )
    end

    it "returns platform-to-hashes map when packages field is present" do
      stub_request(:get, download_url).and_return(
        status: 200,
        body: {
          os: "linux",
          arch: "amd64",
          packages: {
            "linux_amd64" => {
              "hashes" => ["h1:abc123=", "zh:def456"],
              "package_size" => 100_000
            },
            "darwin_arm64" => {
              "hashes" => ["h1:xyz789=", "zh:ghi012"],
              "package_size" => 90_000
            }
          }
        }.to_json
      )

      result = client.all_provider_package_hashes(identifier: "hashicorp/aws", version: "3.42.0")

      expect(result).to eq(
        "linux_amd64" => ["h1:abc123=", "zh:def456"],
        "darwin_arm64" => ["h1:xyz789=", "zh:ghi012"]
      )
    end

    it "rejects non-string package hashes with platform and index context" do
      stub_request(:get, download_url).and_return(
        status: 200,
        body: {
          packages: {
            "linux_amd64" => { "hashes" => ["h1:abc123=", 9_876_543_210] }
          }
        }.to_json
      )

      expect { client.all_provider_package_hashes(identifier: "hashicorp/aws", version: "3.42.0") }
        .to raise_error(TypeError, /packages\.linux_amd64\.hashes\[1\].*string/i) do |error|
          expect(error.message).not_to include("9876543210")
        end
    end

    it "rejects boolean, nested array and object package hashes" do
      stub_request(:get, download_url).and_return(
        { status: 200, body: { packages: { "linux_amd64" => { "hashes" => [false] } } }.to_json },
        { status: 200, body: { packages: { "linux_amd64" => { "hashes" => [["nested"]] } } }.to_json },
        { status: 200, body: { packages: { "linux_amd64" => { "hashes" => [{ "hash" => "nested" }] } } }.to_json }
      )

      3.times do
        expect { client.all_provider_package_hashes(identifier: "hashicorp/aws", version: "3.42.0") }
          .to raise_error(TypeError, /packages\.linux_amd64\.hashes\[0\].*string/i)
      end
    end

    it "does not return a partial map when a later platform has a malformed hash" do
      stub_request(:get, download_url).and_return(
        status: 200,
        body: {
          packages: {
            "linux_amd64" => { "hashes" => ["h1:abc123="] },
            "darwin_arm64" => { "hashes" => ["h1:xyz789=", nil] }
          }
        }.to_json
      )

      expect { client.all_provider_package_hashes(identifier: "hashicorp/aws", version: "3.42.0") }
        .to raise_error(TypeError, /packages\.darwin_arm64\.hashes\[1\].*string/i)
    end

    it "preserves scalar and collection hash coercions and skips non-object platforms" do
      stub_request(:get, download_url).and_return(
        status: 200,
        body: {
          packages: {
            "ignored" => %w(not an object),
            "linux_amd64" => { "hashes" => "zh:single" },
            "darwin_arm64" => { "hashes" => {} },
            "freebsd_386" => { "hashes" => ["", "unknown", "h1:duplicate", "h1:duplicate"] }
          }
        }.to_json
      )

      expect(client.all_provider_package_hashes(identifier: "hashicorp/aws", version: "3.42.0"))
        .to eq(
          "linux_amd64" => ["zh:single"],
          "darwin_arm64" => [],
          "freebsd_386" => ["", "unknown", "h1:duplicate", "h1:duplicate"]
        )
    end

    it "returns empty arrays for missing, null and empty package hashes" do
      stub_request(:get, download_url).and_return(
        status: 200,
        body: {
          packages: {
            "linux_amd64" => {},
            "darwin_arm64" => { "hashes" => nil },
            "freebsd_386" => { "hashes" => [] }
          }
        }.to_json
      )

      expect(client.all_provider_package_hashes(identifier: "hashicorp/aws", version: "3.42.0"))
        .to eq("linux_amd64" => [], "darwin_arm64" => [], "freebsd_386" => [])
    end

    it "returns nil when the registry response is a JSON string" do
      stub_request(:get, download_url).and_return(status: 200, body: "legacy response".to_json)

      expect(client.all_provider_package_hashes(identifier: "hashicorp/aws", version: "3.42.0")).to be_nil
    end

    it "returns an empty map when packages is an empty object" do
      stub_request(:get, download_url).and_return(status: 200, body: { packages: {} }.to_json)

      expect(client.all_provider_package_hashes(identifier: "hashicorp/aws", version: "3.42.0")).to eq({})
    end

    it "returns nil when packages is null or not an object" do
      stub_request(:get, download_url).and_return(
        { status: 200, body: { packages: nil }.to_json },
        { status: 200, body: { packages: "not an object" }.to_json },
        { status: 200, body: { packages: [] }.to_json }
      )

      3.times do
        expect(client.all_provider_package_hashes(identifier: "hashicorp/aws", version: "3.42.0")).to be_nil
      end
    end

    it "rejects a non-object provider response with context" do
      stub_request(:get, download_url).and_return(status: 200, body: [1].to_json)

      expect { client.all_provider_package_hashes(identifier: "hashicorp/aws", version: "3.42.0") }
        .to raise_error(TypeError, /OpenTofu provider package response must be an object/)
    end

    it "returns nil when packages field is absent (e.g. Terraform registry)" do
      stub_request(:get, download_url).and_return(
        status: 200,
        body: {
          os: "linux",
          arch: "amd64",
          filename: "terraform-provider-aws_3.42.0_linux_amd64.zip",
          shasum: "abc123"
        }.to_json
      )

      result = client.all_provider_package_hashes(identifier: "hashicorp/aws", version: "3.42.0")

      expect(result).to be_nil
    end

    it "sends auth token when credentials are configured" do
      hostname = "registry.example.org"
      token = SecureRandom.hex(16)
      credentials = [Dependabot::Credential.new(
        { "type" => "opentofu_registry", "host" => hostname,
          "token" => token }
      )]

      stub_request(:get, "https://#{hostname}/.well-known/terraform.json").and_return(
        body: {
          "modules.v1": "/v1/modules/",
          "providers.v1": "/v1/providers/"
        }.to_json
      )
      stub_request(:get, "https://#{hostname}/v1/providers/corp/thing/1.0.0/download/linux/amd64")
        .and_return(
          status: 200,
          body: {
            os: "linux",
            arch: "amd64",
            packages: {
              "linux_amd64" => { "hashes" => ["h1:foo="] }
            }
          }.to_json
        )

      authed_client = described_class.new(hostname: hostname, credentials: credentials)
      result = authed_client.all_provider_package_hashes(identifier: "corp/thing", version: "1.0.0")

      expect(result).to eq("linux_amd64" => ["h1:foo="])
      expect(WebMock).to have_requested(
        :get, "https://#{hostname}/v1/providers/corp/thing/1.0.0/download/linux/amd64"
      ).with(headers: { "Authorization" => "Bearer #{token}" })
    end
  end

  describe "#service_url_for_registry" do
    sig { returns(String) }
    let(:metadata) { "https://registry.opentofu.org/.well-known/terraform.json" }

    context "when the metadata endpoint is not reachable" do
      it "raises an error" do
        stub_request(:get, metadata).and_return(status: 404)

        expect { client.service_url_for_registry("modules.v1") }
          .to raise_error(Dependabot::RegistryError, /does not support service discovery/)
      end
    end

    context "when the metadata endpoint returns a server error" do
      it "raises a registry error" do
        stub_request(:get, metadata).and_return(status: 500)

        expect { client.service_url_for_registry("modules.v1") }
          .to raise_error(Dependabot::RegistryError, /currently unavailable/)
      end
    end

    context "when the metadata endpoint redirects to another url" do
      it "follows the redirect" do
        stub_request(:get, metadata)
          .and_return(status: 301, headers: { "Location" => "https://example.org/terraform.json" })

        stub_request(:get, "https://example.org/terraform.json")
          .and_return(body: { "modules.v1": "https://example.org/v1/modules/" }.to_json)

        expect(client.service_url_for_registry("modules.v1")).to eql("https://example.org/v1/modules/")
      end
    end

    context "when the service url is an absolute path" do
      it "returns the absolute url" do
        stub_request(:get, metadata)
          .and_return(body: { "modules.v1": "https://registry.example.org/v1/modules/" }.to_json)

        expect(client.service_url_for_registry("modules.v1")).to eql("https://registry.example.org/v1/modules/")
      end
    end

    context "when the service url is an absolute path with a custom https port" do
      it "returns the absolute url" do
        stub_request(:get, metadata)
          .and_return(body: { "modules.v1": "https://registry.example.org:4443/v1/modules/" }.to_json)

        expect(client.service_url_for_registry("modules.v1")).to eql("https://registry.example.org:4443/v1/modules/")
      end
    end

    context "when the service url is an absolute path using plain HTTP" do
      it "raises an error" do
        stub_request(:get, metadata)
          .and_return(body: { "modules.v1": "http://registry.example.org/v1/modules/" }.to_json)

        expect { client.service_url_for_registry("modules.v1") }.to raise_error(/Unsupported scheme provided/)
      end
    end

    context "when the service url is a relative path" do
      it "returns the absolute url" do
        stub_request(:get, metadata).and_return(body: { "modules.v1": "/v1/modules/" }.to_json)

        expect(client.service_url_for_registry("modules.v1")).to eql("https://registry.opentofu.org/v1/modules/")
      end
    end

    context "when the requested service entry is not a string" do
      it "raises a type error with service context" do
        stub_request(:get, metadata)
          .and_return(body: { "modules.v1" => { "url" => "/v1/modules/" } }.to_json)

        expect { client.service_url_for_registry("modules.v1") }
          .to raise_error(TypeError, /modules\.v1.*string/i) do |error|
            expect(error.message).not_to include("/v1/modules/")
          end
      end
    end

    it "keeps structured entries for other services opaque" do
      stub_request(:get, metadata).and_return(
        body: {
          "login.v1" => { "client" => "terraform-cli", "grant_types" => ["authz_code"] },
          "modules.v1" => "/v1/modules/",
          "providers.v1" => "/v1/providers/"
        }.to_json
      )

      expect(client.service_url_for_registry("modules.v1"))
        .to eql("https://registry.opentofu.org/v1/modules/")
      expect(client.service_url_for_registry("providers.v1"))
        .to eql("https://registry.opentofu.org/v1/providers/")
      expect(WebMock).to have_requested(:get, metadata).once
    end

    it "does not cache an invalid discovery document" do
      stub_request(:get, metadata).and_return(
        { status: 200, body: "[" },
        { status: 200, body: { "modules.v1" => "/v1/modules/" }.to_json }
      )

      expect { client.service_url_for_registry("modules.v1") }.to raise_error(JSON::ParserError)
      expect(client.service_url_for_registry("modules.v1"))
        .to eql("https://registry.opentofu.org/v1/modules/")
    end

    it "does not cache an empty discovery response" do
      stub_request(:get, metadata).and_return(
        { status: 200, body: "" },
        { status: 200, body: { "modules.v1" => "/v1/modules/" }.to_json }
      )

      expect { client.service_url_for_registry("modules.v1") }.to raise_error(JSON::ParserError)
      expect(client.service_url_for_registry("modules.v1"))
        .to eql("https://registry.opentofu.org/v1/modules/")
    end

    it "rejects a non-object discovery document with context" do
      stub_request(:get, metadata).and_return(body: ["private value"].to_json)

      expect { client.service_url_for_registry("modules.v1") }
        .to raise_error(TypeError, /OpenTofu service discovery response must be an object/)
    end

    context "when the metadata endpoint is not reachable with Timeout error" do
      it "raises an error" do
        stub_request(:get, metadata).to_raise(Excon::Error::Timeout)

        expect do
          client.service_url_for_registry("modules.v1")
        end.to raise_error(Dependabot::PrivateSourceBadResponse)
      end
    end

    context "when the service url is not available" do
      it "raises an error" do
        stub_request(:get, metadata).and_return(body: { "modules.v1": "/v1/modules/" }.to_json)

        expect do
          client.service_url_for_registry("providers.v1")
        end.to raise_error(Dependabot::DependabotError, /does not support required service/)
      end
    end
  end

  describe ".all_oci_tags" do
    context "with OCI tag pages" do
      # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
      sig { returns(String) }
      let(:registry_host) { "tag-pages.example.org" }

      sig { returns(String) }
      let(:artifact_identifier) { "#{registry_host}/example/module" }

      sig { returns(String) }
      let(:tags_url) { "https://#{registry_host}/v2/example/module/tags/list" }

      sig { returns(String) }
      let(:tag_response_body) { '{"tags":["v1.0.0",2,null,"latest","v1.0.0","1.17.2+backport-1"]}' }
      # rubocop:enable RSpec/ScatteredLet

      before do
        stub_request(:get, tags_url).to_return(status: 200, body: tag_response_body)
      end

      it "retains accepted values, raw tags and duplicates" do
        tags = described_class.all_oci_tags(artifact_identifier: artifact_identifier)

        expect(tags.map(&:to_s)).to eq(%w(v1.0.0 2 v1.0.0 1.17.2+backport-1))
      end

      context "with a malformed consumed tag" do
        sig { returns(String) }
        let(:tag_response_body) { '{"tags":["v1.0.0",["sentinel-tag-value"]]}' }

        it "reports the consumed tag index without exposing its value" do
          expect { described_class.all_oci_tags(artifact_identifier: artifact_identifier) }
            .to raise_error(TypeError, /OCI tag response tags\[1\].*string, integer, or null/) do |error|
              expect(error.message).not_to include("sentinel-tag-value")
            end
        end
      end

      context "with paginated tag lists" do
        sig { returns(String) }
        let(:tag_response_body) { '{"tags":["latest","v1.0.0",2,null]}' }

        before do
          stub_request(:get, tags_url)
            .to_return(
              status: 200,
              body: tag_response_body,
              headers: { "Link" => '</v2/example/module/tags/list?n=2&last=first>; rel="next"' }
            )
          stub_request(:get, tags_url)
            .with(query: { "n" => "2", "last" => "first" })
            .to_return(
              status: 200,
              body: '{"tags":["v1.0.0","1.17.2+backport-1"]}',
              headers: { "Link" => "<#{tags_url}?n=2&last=second>; rel=next" }
            )
          stub_request(:get, tags_url)
            .with(query: { "n" => "2", "last" => "second" })
            .to_return(status: 200, body: '{"tags":["3.0.0"]}')
        end

        it "follows supported links while retaining raw order and duplicate tags" do
          tags = described_class.all_oci_tags(artifact_identifier: artifact_identifier)

          expect(tags.map(&:to_s)).to eq(%w(v1.0.0 2 v1.0.0 1.17.2+backport-1 3.0.0))
          WebMock.assert_requested(:get, tags_url, query: { "n" => "2", "last" => "first" }, times: 1)
          WebMock.assert_requested(:get, tags_url, query: { "n" => "2", "last" => "second" }, times: 1)
        end
      end

      it "preserves missing, scalar and legacy empty collection conversion" do
        [
          ["{}", []],
          ['{"tags":null}', []],
          ['{"tags":[]}', []],
          ['{"tags":{}}', []],
          ['{"tags":"v1.0.0"}', ["v1.0.0"]],
          ['{"tags":2}', ["2"]],
          ['{"tags":[null,0,""]}', ["0"]]
        ].each do |body, expected|
          stub_request(:get, tags_url).to_return(status: 200, body: body)

          tags = described_class.all_oci_tags(artifact_identifier: artifact_identifier)

          expect(tags.map(&:to_s)).to eq(expected)
        end
      end

      context "with a later page" do
        before do
          stub_request(:get, tags_url)
            .to_return(
              status: 200,
              body: '{"tags":["v1.0.0"]}',
              headers: { "Link" => '</v2/example/module/tags/list?page=2>; rel="next"' }
            )
          stub_request(:get, tags_url)
            .with(query: { "page" => "2" })
            .to_return(
              status: 200,
              body: '{"tags":["v2.0.0",false]}',
              headers: { "Link" => '</v2/example/module/tags/list?page=3>; rel="next"' }
            )
        end

        it "raises on a malformed tag before following another link" do
          expect { described_class.all_oci_tags(artifact_identifier: artifact_identifier) }
            .to raise_error(TypeError, /OCI tag response tags\[1\]/)
          expect(WebMock).not_to have_requested(:get, tags_url).with(query: { "page" => "3" })
        end

        it "does not return a valid prefix when the next page fails" do
          stub_request(:get, tags_url)
            .with(query: { "page" => "2" })
            .to_return(status: 404, body: "{")

          expect { described_class.all_oci_tags(artifact_identifier: artifact_identifier) }
            .to raise_error(Dependabot::DependabotError, /not found/)
        end
      end

      it "does not decode authentication-error bodies" do
        [401, 403].each do |status|
          stub_request(:get, tags_url).to_return(status: status, body: "{")

          expect { described_class.all_oci_tags(artifact_identifier: artifact_identifier) }
            .to raise_error(Dependabot::PrivateSourceAuthenticationFailure)
        end
      end

      it "preserves missing-repository and other HTTP errors without decoding their bodies" do
        [404, 418].each do |status|
          stub_request(:get, tags_url).to_return(status: status, body: "{")

          expect { described_class.all_oci_tags(artifact_identifier: artifact_identifier) }
            .to raise_error(Dependabot::DependabotError, /OCI/)
        end
      end

      context "with invalid JSON" do
        sig { returns(String) }
        let(:tag_response_body) { "{" }

        it "preserves the JSON syntax-error class" do
          expect { described_class.all_oci_tags(artifact_identifier: artifact_identifier) }
            .to raise_error(JSON::ParserError)
        end
      end

      context "with a non-object response" do
        sig { returns(String) }
        let(:tag_response_body) { "[]" }

        it "reports the consumed response shape" do
          expect { described_class.all_oci_tags(artifact_identifier: artifact_identifier) }
            .to raise_error(TypeError, /OCI tag response must be an object/)
        end
      end

      it "preserves the tag-request transport error mapping" do
        stub_request(:get, tags_url).to_raise(Excon::Error::Socket.new(IOError.new("offline")))

        expect { described_class.all_oci_tags(artifact_identifier: artifact_identifier) }
          .to raise_error(Dependabot::PrivateSourceBadResponse)
      end
    end

    context "with an anonymous Bearer challenge" do
      # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
      sig { returns(String) }
      let(:registry_host) { "anonymous.example.org" }

      sig { returns(String) }
      let(:artifact_identifier) { "#{registry_host}/example/module" }

      sig { returns(String) }
      let(:tags_url) { "https://#{registry_host}/v2/example/module/tags/list" }

      sig { returns(String) }
      let(:token_realm) { "https://auth.example.org/#{SecureRandom.hex(8)}/token" }

      sig { returns(T::Hash[String, String]) }
      let(:token_query) { { "service" => registry_host, "scope" => "repository:example/module:pull" } }

      sig { returns(String) }
      let(:challenge) do
        %(Bearer realm="#{token_realm}",service="#{registry_host}",scope="repository:example/module:pull")
      end

      sig { returns(String) }
      let(:token_response_body) { '{"token":"repaired-token"}' }
      # rubocop:enable RSpec/ScatteredLet

      before do
        stub_request(:get, tags_url)
          .with { |request| request.headers["Authorization"].nil? }
          .to_return(status: 401, headers: { "WWW-Authenticate" => challenge })
        stub_request(:get, token_realm)
          .with(query: token_query)
          .to_return(status: 200, body: token_response_body)
        stub_request(:get, tags_url)
          .with(headers: { "Authorization" => "Bearer repaired-token" })
          .to_return(status: 200, body: '{"tags":["v1.0.0"]}')
      end

      it "rejects malformed tokens without poisoning a repaired token response" do
        stub_request(:get, token_realm)
          .with(query: token_query)
          .to_return(status: 200, body: '{"token":["sentinel-token-value"],"expires_in":60}')

        expect { described_class.all_oci_tags(artifact_identifier: artifact_identifier) }
          .to raise_error(Dependabot::PrivateSourceAuthenticationFailure) do |error|
          expect(error.message).not_to include("sentinel-token-value")
        end

        stub_request(:get, token_realm)
          .with(query: token_query)
          .to_return(status: 200, body: '{"token":"repaired-token","expires_in":60}')

        tags = described_class.all_oci_tags(artifact_identifier: artifact_identifier)
        expect(tags.map(&:to_s)).to eq(["v1.0.0"])
        WebMock.assert_requested(:get, token_realm, query: token_query, times: 2)
      end

      it "reuses the default lifetime until the exact safety-margin boundary" do
        now = Time.utc(2026, 1, 1)
        allow(Time).to receive(:now).and_return(now)
        described_class.all_oci_tags(artifact_identifier: artifact_identifier)
        allow(Time).to receive(:now).and_return(now + 49)
        described_class.all_oci_tags(artifact_identifier: artifact_identifier)
        allow(Time).to receive(:now).and_return(now + 50)
        tags = described_class.all_oci_tags(artifact_identifier: artifact_identifier)

        expect(tags.map(&:to_s)).to eq(["v1.0.0"])
        WebMock.assert_requested(:get, token_realm, query: token_query, times: 2)
        WebMock.assert_requested(:get, tags_url, times: 3) do |request|
          request.headers["Authorization"].nil?
        end
      end

      context "with a coercible string lifetime" do
        sig { returns(String) }
        let(:token_response_body) { '{"token":"repaired-token","expires_in":"70 seconds"}' }

        it "preserves integer-prefix conversion before applying the margin" do
          now = Time.utc(2026, 1, 1)
          allow(Time).to receive(:now).and_return(now)
          described_class.all_oci_tags(artifact_identifier: artifact_identifier)
          allow(Time).to receive(:now).and_return(now + 59)
          described_class.all_oci_tags(artifact_identifier: artifact_identifier)
          allow(Time).to receive(:now).and_return(now + 60)
          tags = described_class.all_oci_tags(artifact_identifier: artifact_identifier)

          expect(tags.map(&:to_s)).to eq(["v1.0.0"])
          WebMock.assert_requested(:get, token_realm, query: token_query, times: 2)
        end
      end

      context "with a fractional lifetime" do
        sig { returns(String) }
        let(:token_response_body) { '{"token":"repaired-token","expires_in":64.9}' }

        it "truncates the lifetime rather than rounding it" do
          now = Time.utc(2026, 1, 1)
          allow(Time).to receive(:now).and_return(now)
          described_class.all_oci_tags(artifact_identifier: artifact_identifier)
          allow(Time).to receive(:now).and_return(now + 54)
          tags = described_class.all_oci_tags(artifact_identifier: artifact_identifier)

          expect(tags.map(&:to_s)).to eq(["v1.0.0"])
          WebMock.assert_requested(:get, token_realm, query: token_query, times: 2)
        end
      end

      context "with a null lifetime" do
        sig { returns(String) }
        let(:token_response_body) { '{"token":"repaired-token","expires_in":null}' }

        it "keeps zero conversion rather than using the missing-field default" do
          allow(Time).to receive(:now).and_return(Time.utc(2026, 1, 1))
          described_class.all_oci_tags(artifact_identifier: artifact_identifier)
          tags = described_class.all_oci_tags(artifact_identifier: artifact_identifier)

          expect(tags.map(&:to_s)).to eq(["v1.0.0"])
          WebMock.assert_requested(:get, token_realm, query: token_query, times: 2)
        end
      end

      it "keys reuse by the complete token URL, including scope" do
        described_class.all_oci_tags(artifact_identifier: artifact_identifier)
        other_query = token_query.merge("scope" => "repository:other/module:pull")
        other_challenge =
          %(Bearer realm="#{token_realm}",service="#{registry_host}",scope="repository:other/module:pull")
        stub_request(:get, tags_url)
          .with { |request| request.headers["Authorization"].nil? }
          .to_return(status: 401, headers: { "WWW-Authenticate" => other_challenge })
        stub_request(:get, token_realm)
          .with(query: other_query)
          .to_return(status: 200, body: '{"token":"other-token"}')
        stub_request(:get, tags_url)
          .with(headers: { "Authorization" => "Bearer other-token" })
          .to_return(status: 200, body: '{"tags":["v2.0.0"]}')

        tags = described_class.all_oci_tags(artifact_identifier: artifact_identifier)

        expect(tags.map(&:to_s)).to eq(["v2.0.0"])
        WebMock.assert_requested(:get, token_realm, query: token_query, times: 1)
        WebMock.assert_requested(:get, token_realm, query: other_query, times: 1)
      end

      it "does not reuse an expired token when refresh fails" do
        now = Time.utc(2026, 1, 1)
        allow(Time).to receive(:now).and_return(now)
        described_class.all_oci_tags(artifact_identifier: artifact_identifier)
        stub_request(:get, token_realm)
          .with(query: token_query)
          .to_return(status: 404, body: "{")
        allow(Time).to receive(:now).and_return(now + 50)

        expect { described_class.all_oci_tags(artifact_identifier: artifact_identifier) }
          .to raise_error(Dependabot::PrivateSourceAuthenticationFailure)

        WebMock.assert_requested(
          :get, tags_url, headers: { "Authorization" => "Bearer repaired-token" }, times: 1
        )
      end

      it "keeps unsuccessful token responses on the authentication-failure path" do
        [
          [200, "{}"],
          [200, "[]"],
          [200, '{"token":false}'],
          [200, '{"token":42}'],
          [200, '{"access_token":"not-a-token-synonym"}'],
          [200, '{"token":"repaired-token","expires_in":false}'],
          [200, "{"],
          [404, "{"]
        ].each do |status, body|
          stub_request(:get, token_realm)
            .with(query: token_query)
            .to_return(status: status, body: body)

          expect { described_class.all_oci_tags(artifact_identifier: artifact_identifier) }
            .to raise_error(Dependabot::PrivateSourceAuthenticationFailure)
        end
      end

      it "preserves the anonymous-auth fallback for token transport failures" do
        stub_request(:get, token_realm)
          .with(query: token_query)
          .to_raise(Excon::Error::Timeout)

        expect { described_class.all_oci_tags(artifact_identifier: artifact_identifier) }
          .to raise_error(Dependabot::PrivateSourceAuthenticationFailure)
      end

      it "does not attempt anonymous authentication with explicit Basic credentials" do
        credentials = [
          Dependabot::Credential.new(
            "type" => "opentofu_registry", "registry" => registry_host, "username" => "user", "password" => "pass"
          )
        ]
        stub_request(:get, tags_url)
          .with(headers: { "Authorization" => "Basic dXNlcjpwYXNz" })
          .to_return(status: 401, headers: { "WWW-Authenticate" => challenge })

        expect do
          described_class.all_oci_tags(artifact_identifier: artifact_identifier, credentials: credentials)
        end.to raise_error(Dependabot::PrivateSourceAuthenticationFailure)
        expect(WebMock).not_to have_requested(:get, token_realm).with(query: token_query)
      end

      context "with an empty token string" do
        sig { returns(String) }
        let(:token_response_body) { '{"token":""}' }

        it "preserves the existing authenticated retry for empty strings" do
          stub_request(:get, tags_url)
            .with(headers: { "Authorization" => "Bearer " })
            .to_return(status: 200, body: '{"tags":["1.0.0"]}')

          tags = described_class.all_oci_tags(artifact_identifier: artifact_identifier)

          expect(tags.map(&:to_s)).to eq(["1.0.0"])
        end
      end
    end

    it "accepts terraform_registry credentials for OCI tag listing" do
      host = "registry.example.org"
      token = SecureRandom.hex(16)
      credentials = [Dependabot::Credential.new({ "type" => "terraform_registry", "host" => host, "token" => token })]

      stub_request(:get, "https://#{host}/v2/example/module/tags/list")
        .with(headers: { "Authorization" => "Bearer #{token}" })
        .and_return(status: 200, body: { tags: ["1.0.0"] }.to_json)

      tags = described_class.all_oci_tags(
        artifact_identifier: "#{host}/example/module",
        credentials: credentials
      )

      expect(tags).to contain_exactly(Gem::Version.new("1.0.0"))
      expect(WebMock).to have_requested(:get, "https://#{host}/v2/example/module/tags/list")
        .with(headers: { "Authorization" => "Bearer #{token}" })
    end

    it "uses the last matching credential when multiple credentials match the same host" do
      host = "registry.example.org"
      first_token = SecureRandom.hex(16)
      last_token = SecureRandom.hex(16)
      credentials = [
        Dependabot::Credential.new({ "type" => "opentofu_registry", "host" => host, "token" => first_token }),
        Dependabot::Credential.new({ "type" => "terraform_registry", "host" => host, "token" => last_token })
      ]

      stub_request(:get, "https://#{host}/v2/example/module/tags/list")
        .with(headers: { "Authorization" => "Bearer #{last_token}" })
        .and_return(status: 200, body: { tags: ["1.0.0"] }.to_json)

      described_class.all_oci_tags(
        artifact_identifier: "#{host}/example/module",
        credentials: credentials
      )

      expect(WebMock).to have_requested(:get, "https://#{host}/v2/example/module/tags/list")
        .with(headers: { "Authorization" => "Bearer #{last_token}" })
    end
  end
end
