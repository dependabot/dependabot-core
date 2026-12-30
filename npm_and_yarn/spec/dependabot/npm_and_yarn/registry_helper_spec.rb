# typed: true
# frozen_string_literal: true

require "dependabot/dependency_file"
require "dependabot/npm_and_yarn/registry_helper"
require "spec_helper"

RSpec.describe Dependabot::NpmAndYarn::RegistryHelper do
  let(:npmrc_file) do
    Dependabot::DependencyFile.new(
      name: ".npmrc",
      content: <<~NPMRC
        registry=https://custom-registry.com/
        _authToken=custom-token
      NPMRC
    )
  end

  let(:npmrc_without_token_file) do
    Dependabot::DependencyFile.new(
      name: ".npmrc",
      content: <<~NPMRC
        registry=https://custom-registry.com/
      NPMRC
    )
  end

  let(:empty_npmrc_file) do
    Dependabot::DependencyFile.new(name: ".npmrc", content: "")
  end

  let(:default_registry_npmrc_file) do
    Dependabot::DependencyFile.new(
      name: ".npmrc",
      content: <<~NPMRC
        registry=https://registry.npmjs.org/
        _authToken=default-token
      NPMRC
    )
  end

  let(:yarnrc_file) do
    Dependabot::DependencyFile.new(
      name: ".yarnrc",
      content: <<~YARNRC
        registry "https://yarn-registry.com/"
        "@scope:registry" "https://custom-registry.example.com/"
        "_authToken" "your-auth-token-here"
      YARNRC
    )
  end

  let(:yarnrc_without_token_file) do
    Dependabot::DependencyFile.new(
      name: ".yarnrc",
      content: <<~YARNRC
        registry "https://yarn-registry.com/"
      YARNRC
    )
  end

  let(:empty_yarnrc_file) do
    Dependabot::DependencyFile.new(name: ".yarnrc", content: "")
  end

  let(:yarnrc_yml_file) do
    Dependabot::DependencyFile.new(
      name: "yarnrc.yml",
      content: <<~YAML
        npmRegistryServer: "https://yarnrc-yml-registry.com/"
        npmAuthToken: "yarnrc-yml-token"
      YAML
    )
  end

  let(:yarnrc_yml_without_token_file) do
    Dependabot::DependencyFile.new(
      name: "yarnrc.yml",
      content: <<~YAML
        npmRegistryServer: "https://yarnrc-yml-registry.com/"
      YAML
    )
  end

  let(:empty_yarnrc_yml_file) do
    Dependabot::DependencyFile.new(name: "yarnrc.yml", content: "")
  end

  describe ".normalize_registry_url" do
    it "adds https scheme when missing" do
      expect(described_class.normalize_registry_url("my-registry.com/npm")).to eq("https://my-registry.com/npm")
    end

    it "preserves an existing https scheme" do
      expect(described_class.normalize_registry_url("https://my-registry.com/npm")).to eq("https://my-registry.com/npm")
    end

    it "strips a single trailing slash" do
      expect(described_class.normalize_registry_url("https://my-registry.com/npm/")).to eq("https://my-registry.com/npm")
    end

    it "strips multiple trailing slashes" do
      expect(described_class.normalize_registry_url("https://my-registry.com/npm///")).to eq("https://my-registry.com/npm")
    end

    it "preserves a path component while stripping the trailing slash" do
      expect(described_class.normalize_registry_url("https://host.example.com/npm/")).to eq("https://host.example.com/npm")
    end
  end

  describe "#registry_url" do
    it "returns the normalized registry from npmrc" do
      expect(described_class.new({ npmrc: npmrc_file }, []).registry_url).to eq("https://custom-registry.com")
    end

    it "returns a replaces-base credential registry without fetching integrity keys" do
      credentials = [
        Dependabot::Credential.new(
          { "type" => "npm_registry", "registry" => "artifactory.example.com/npm", "replaces-base" => true }
        )
      ]

      expect(described_class.new({}, credentials).registry_url).to eq("https://artifactory.example.com/npm")
      expect(a_request(:any, /artifactory|registry\.npmjs\.org/)).not_to have_been_made
    end

    it "ignores invalid UTF-8 bytes in the npmrc" do
      content = "registry=https://custom-registry.com/\n# caf\xE9\n".dup.force_encoding("UTF-8")
      file = Dependabot::DependencyFile.new(name: ".npmrc", content: content)

      expect(described_class.new({ npmrc: file }, []).registry_url).to eq("https://custom-registry.com")
    end

    it "falls back to the public npm registry" do
      expect(described_class.new({ npmrc: empty_npmrc_file }, []).registry_url).to eq("https://registry.npmjs.org")
    end
  end

  describe "#find_corepack_env_variables" do
    let(:npm_signing_keys) do
      [{
        "expires" => nil,
        "keyid" => "SHA256:npm",
        "keytype" => "ecdsa-sha2-nistp256",
        "scheme" => "ecdsa-sha2-nistp256",
        "key" => "npm-public-key"
      }]
    end

    let(:registry_signing_keys) do
      [{
        "expires" => nil,
        "keyid" => "SHA256:registry",
        "keytype" => "ecdsa-sha2-nistp256",
        "scheme" => "ecdsa-sha2-nistp256",
        "key" => "registry-public-key"
      }]
    end

    # Reset the per-job integrity-keys cache around each example so fetches are
    # fresh and no fake keys leak into other specs in the same process.
    before { described_class.instance_variable_set(:@integrity_keys_cache, {}) }
    after { described_class.instance_variable_set(:@integrity_keys_cache, {}) }

    context "when npmrc is provided" do
      let(:registry_config_files) { { npmrc: npmrc_file } }

      it "returns registry from npmrc with trailing slash stripped" do
        helper = described_class.new(registry_config_files, [])
        env_variables = helper.find_corepack_env_variables
        expect(env_variables).to eq(
          "COREPACK_NPM_REGISTRY" => "https://custom-registry.com",
          "npm_config_registry" => "https://custom-registry.com",
          "COREPACK_NPM_TOKEN" => "custom-token",
          "registry" => "https://custom-registry.com"
        )
      end
    end

    context "when credentials are provided with npm_registry type and replaces-base" do
      let(:registry_config_files) { {} }
      let(:credentials) do
        [
          {
            "type" => "npm_registry",
            "registry" => "artifactory.example.com/npm",
            "token" => "my-token",
            "replaces-base" => true
          }
        ]
      end

      before do
        stub_request(:get, "https://registry.npmjs.org/-/npm/v1/keys")
          .to_return(status: 200, body: JSON.generate({ "keys" => npm_signing_keys }))
        stub_request(:get, "https://artifactory.example.com/npm/-/npm/v1/keys")
          .with(headers: { "Authorization" => "Bearer my-token" })
          .to_return(status: 200, body: JSON.generate({ "keys" => registry_signing_keys }))
      end

      it "returns registry with https scheme and merged Corepack integrity keys" do
        helper = described_class.new(registry_config_files, credentials)
        env_variables = helper.find_corepack_env_variables
        expect(env_variables).to eq(
          "COREPACK_NPM_REGISTRY" => "https://artifactory.example.com/npm",
          "npm_config_registry" => "https://artifactory.example.com/npm",
          "COREPACK_NPM_TOKEN" => "my-token",
          "registry" => "https://artifactory.example.com/npm",
          "COREPACK_INTEGRITY_KEYS" => JSON.generate("npm" => npm_signing_keys + registry_signing_keys)
        )
      end

      context "when a key endpoint fetch fails" do
        before do
          stub_request(:get, "https://artifactory.example.com/npm/-/npm/v1/keys")
            .to_return(status: 500, body: "boom")
        end

        it "leaves Corepack integrity keys unset rather than disabling verification" do
          helper = described_class.new(registry_config_files, credentials)
          env_variables = helper.find_corepack_env_variables
          expect(env_variables).not_to have_key("COREPACK_INTEGRITY_KEYS")
        end
      end

      context "when a key endpoint returns a malformed keys payload" do
        before do
          stub_request(:get, "https://artifactory.example.com/npm/-/npm/v1/keys")
            .to_return(status: 200, body: JSON.generate({ "keys" => ["invalid"] }))
        end

        it "leaves Corepack integrity keys unset rather than emitting an invalid payload" do
          helper = described_class.new(registry_config_files, credentials)
          env_variables = helper.find_corepack_env_variables
          expect(env_variables).not_to have_key("COREPACK_INTEGRITY_KEYS")
        end
      end

      context "when the npm key endpoint returns an empty keys array" do
        before do
          stub_request(:get, "https://registry.npmjs.org/-/npm/v1/keys")
            .to_return(status: 200, body: JSON.generate({ "keys" => [] }))
        end

        it "leaves Corepack integrity keys unset rather than dropping npm trust" do
          helper = described_class.new(registry_config_files, credentials)
          env_variables = helper.find_corepack_env_variables
          expect(env_variables).not_to have_key("COREPACK_INTEGRITY_KEYS")
        end
      end
    end

    context "when the replaces-base registry uses a plaintext http scheme" do
      let(:registry_config_files) { {} }
      let(:credentials) do
        [
          {
            "type" => "npm_registry",
            "registry" => "http://artifactory.example.com/npm",
            "token" => "my-token",
            "replaces-base" => true
          }
        ]
      end

      it "does not fetch signing keys over http and leaves integrity keys unset" do
        helper = described_class.new(registry_config_files, credentials)
        env_variables = helper.find_corepack_env_variables
        expect(env_variables).not_to have_key("COREPACK_INTEGRITY_KEYS")
        expect(WebMock).not_to have_requested(:get, %r{/-/npm/v1/keys})
      end
    end

    context "when a key endpoint responds with a redirect" do
      let(:registry_config_files) { {} }
      let(:credentials) do
        [
          {
            "type" => "npm_registry",
            "registry" => "artifactory.example.com/npm",
            "token" => "my-token",
            "replaces-base" => true
          }
        ]
      end

      before do
        stub_request(:get, "https://registry.npmjs.org/-/npm/v1/keys")
          .to_return(status: 200, body: JSON.generate({ "keys" => npm_signing_keys }))
        stub_request(:get, "https://artifactory.example.com/npm/-/npm/v1/keys")
          .to_return(status: 301, headers: { "Location" => "http://artifactory.example.com/npm/-/npm/v1/keys" })
      end

      it "does not follow the redirect and leaves integrity keys unset" do
        helper = described_class.new(registry_config_files, credentials)
        env_variables = helper.find_corepack_env_variables
        expect(env_variables).not_to have_key("COREPACK_INTEGRITY_KEYS")
        expect(WebMock).not_to have_requested(:get, "http://artifactory.example.com/npm/-/npm/v1/keys")
      end
    end

    context "when credentials are provided as Dependabot::Credential objects" do
      let(:registry_config_files) { {} }
      let(:credentials) do
        [
          Dependabot::Credential.new(
            "type" => "npm_registry",
            "registry" => "artifactory.example.com/npm",
            "token" => "my-token",
            "replaces-base" => true
          )
        ]
      end

      before do
        stub_request(:get, "https://registry.npmjs.org/-/npm/v1/keys")
          .to_return(status: 200, body: JSON.generate({ "keys" => npm_signing_keys }))
        stub_request(:get, "https://artifactory.example.com/npm/-/npm/v1/keys")
          .with(headers: { "Authorization" => "Bearer my-token" })
          .to_return(status: 200, body: JSON.generate({ "keys" => registry_signing_keys }))
      end

      it "uses the replaces_base? predicate and sets merged Corepack integrity keys" do
        helper = described_class.new(registry_config_files, credentials)
        env_variables = helper.find_corepack_env_variables
        expect(env_variables["COREPACK_INTEGRITY_KEYS"])
          .to eq(JSON.generate("npm" => npm_signing_keys + registry_signing_keys))
      end
    end

    context "when a credential has replaces-base as a non-boolean truthy value" do
      let(:registry_config_files) { {} }
      let(:credentials) do
        [
          {
            "type" => "npm_registry",
            "registry" => "artifactory.example.com/npm",
            "token" => "my-token",
            "replaces-base" => "false"
          }
        ]
      end

      it "does not treat the registry as replaces-base" do
        helper = described_class.new(registry_config_files, credentials)
        env_variables = helper.find_corepack_env_variables
        expect(env_variables).not_to have_key("COREPACK_INTEGRITY_KEYS")
        expect(env_variables).not_to have_key("COREPACK_NPM_REGISTRY")
      end
    end

    context "when credentials are provided with a trailing slash in the registry URL" do
      let(:registry_config_files) { {} }
      let(:credentials) do
        [
          {
            "type" => "npm_registry",
            "registry" => "artifactory.example.com/npm/",
            "token" => "my-token",
            "replaces-base" => true
          }
        ]
      end

      before do
        stub_request(:get, "https://registry.npmjs.org/-/npm/v1/keys")
          .to_return(status: 200, body: JSON.generate({ "keys" => npm_signing_keys }))
        stub_request(:get, "https://artifactory.example.com/npm/-/npm/v1/keys")
          .to_return(status: 200, body: JSON.generate({ "keys" => registry_signing_keys }))
      end

      it "strips the trailing slash from the registry URL" do
        helper = described_class.new(registry_config_files, credentials)
        env_variables = helper.find_corepack_env_variables
        expect(env_variables).to eq(
          "COREPACK_NPM_REGISTRY" => "https://artifactory.example.com/npm",
          "npm_config_registry" => "https://artifactory.example.com/npm",
          "COREPACK_NPM_TOKEN" => "my-token",
          "registry" => "https://artifactory.example.com/npm",
          "COREPACK_INTEGRITY_KEYS" => JSON.generate("npm" => npm_signing_keys + registry_signing_keys)
        )
      end
    end

    context "when credentials are provided without replaces-base" do
      let(:registry_config_files) { {} }
      let(:credentials) do
        [
          {
            "type" => "npm_registry",
            "registry" => "artifactory.example.com/npm",
            "token" => "my-token",
            "replaces-base" => false
          }
        ]
      end

      it "does not set Corepack integrity keys and does not fetch keys" do
        helper = described_class.new(registry_config_files, credentials)
        env_variables = helper.find_corepack_env_variables
        expect(env_variables).not_to have_key("COREPACK_INTEGRITY_KEYS")
        expect(WebMock).not_to have_requested(:get, "https://registry.npmjs.org/-/npm/v1/keys")
      end
    end

    context "when no private registry is configured" do
      let(:registry_config_files) { {} }

      it "does not set Corepack integrity keys" do
        helper = described_class.new(registry_config_files, [])
        env_variables = helper.find_corepack_env_variables
        expect(env_variables).not_to have_key("COREPACK_INTEGRITY_KEYS")
      end
    end

    context "when npmrc has registry but no token" do
      let(:registry_config_files) { { npmrc: npmrc_without_token_file } }

      it "returns only the registry from npmrc with trailing slash stripped" do
        helper = described_class.new(registry_config_files, [])
        env_variables = helper.find_corepack_env_variables
        expect(env_variables).to eq(
          "COREPACK_NPM_REGISTRY" => "https://custom-registry.com",
          "npm_config_registry" => "https://custom-registry.com",
          "registry" => "https://custom-registry.com"
        )
      end
    end

    context "when npmrc points to the default npm registry" do
      let(:registry_config_files) { { npmrc: default_registry_npmrc_file } }

      it "does not disable corepack integrity verification" do
        helper = described_class.new(registry_config_files, [])
        env_variables = helper.find_corepack_env_variables

        expect(env_variables).to eq(
          "COREPACK_NPM_TOKEN" => "default-token"
        )
      end
    end

    context "when yarnrc is provided" do
      let(:registry_config_files) { { yarnrc: yarnrc_file } }

      it "returns registry from yarnrc with trailing slash stripped" do
        helper = described_class.new(registry_config_files, [])
        env_variables = helper.find_corepack_env_variables
        expect(env_variables).to eq(
          "COREPACK_NPM_REGISTRY" => "https://yarn-registry.com",
          "npm_config_registry" => "https://yarn-registry.com",
          "COREPACK_NPM_TOKEN" => "your-auth-token-here",
          "registry" => "https://yarn-registry.com"
        )
      end
    end

    context "when yarnrc has registry but no token" do
      let(:registry_config_files) { { yarnrc: yarnrc_without_token_file } }

      it "returns only the registry from yarnrc with trailing slash stripped" do
        helper = described_class.new(registry_config_files, [])
        env_variables = helper.find_corepack_env_variables
        expect(env_variables).to eq(
          "COREPACK_NPM_REGISTRY" => "https://yarn-registry.com",
          "npm_config_registry" => "https://yarn-registry.com",
          "registry" => "https://yarn-registry.com"
        )
      end
    end

    context "when yarnrc.yml is provided" do
      let(:registry_config_files) { { yarnrc_yml: yarnrc_yml_file } }

      it "returns registry from yarnrc.yml with trailing slash stripped" do
        helper = described_class.new(registry_config_files, [])
        env_variables = helper.find_corepack_env_variables
        expect(env_variables).to eq(
          "COREPACK_NPM_REGISTRY" => "https://yarnrc-yml-registry.com",
          "npm_config_registry" => "https://yarnrc-yml-registry.com",
          "COREPACK_NPM_TOKEN" => "yarnrc-yml-token",
          "registry" => "https://yarnrc-yml-registry.com"
        )
      end
    end

    context "when yarnrc.yml has registry but no token" do
      let(:registry_config_files) { { yarnrc_yml: yarnrc_yml_without_token_file } }

      it "returns only the registry from yarnrc.yml with trailing slash stripped" do
        helper = described_class.new(registry_config_files, [])
        env_variables = helper.find_corepack_env_variables
        expect(env_variables).to eq(
          "COREPACK_NPM_REGISTRY" => "https://yarnrc-yml-registry.com",
          "npm_config_registry" => "https://yarnrc-yml-registry.com",
          "registry" => "https://yarnrc-yml-registry.com"
        )
      end
    end
  end
end
