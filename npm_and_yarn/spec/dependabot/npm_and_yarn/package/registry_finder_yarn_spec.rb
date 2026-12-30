# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/credential"
require "dependabot/npm_and_yarn/package/registry_finder"

RSpec.describe Dependabot::NpmAndYarn::Package::RegistryFinder do
  extend T::Sig

  sig { returns(Dependabot::NpmAndYarn::Package::RegistryFinder) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:finder) do
    replacement = Dependabot::Credential.new(
      { "type" => "npm_registry", "registry" => "fallback.example", "replaces-base" => true }
    )
    described_class.new(
      dependency: nil,
      credentials: [replacement],
      yarnrc_yml_file: Dependabot::DependencyFile.new(name: ".yarnrc.yml", content: yaml)
    )
  end

  sig { returns(String) }
  let(:yaml) do
    <<~YAML
      npmRegistryServer: " https://global.example/a b/ "
      npmScopes: true
    YAML
  end

  it "checks the scopes mapping only for scoped packages" do
    expect(finder.registry_from_rc("pkg")).to eq("https://global.example/a%20b/")
    expect { finder.registry_from_rc("@acme/pkg") }
      .to raise_error(TypeError, "/.yarnrc.yml: npmScopes must be a mapping")
  end

  context "with a non-mapping root" do
    sig { returns(String) }
    let(:yaml) { "[]" }

    it "falls back to the replacement registry" do
      expect(finder.registry_from_rc("pkg")).to eq("https://fallback.example")
    end
  end

  context "with an explicit null global registry" do
    sig { returns(String) }
    let(:yaml) { "npmRegistryServer: null" }

    it "skips the replacement registry" do
      expect(finder.registry_from_rc("pkg")).to eq("https://registry.npmjs.org")
    end
  end

  context "with a scoped registry and a malformed global server" do
    sig { returns(String) }
    let(:yaml) do
      <<~YAML
        npmRegistryServer: []
        npmScopes:
          acme:
            npmRegistryServer: " https://scoped.example/a b/ "
      YAML
    end

    it "normalizes the selected URL without reading the global setting" do
      expect(finder.registry_from_rc("@acme/pkg")).to eq("https://scoped.example/a%20b/")
    end
  end
end
