# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/bun/package/registry_finder"

RSpec.describe Dependabot::Bun::Package::RegistryFinder do
  extend T::Sig

  sig { returns(Dependabot::Bun::Package::RegistryFinder) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:finder) do
    described_class.new(
      dependency: nil,
      credentials: [],
      yarnrc_yml_file: Dependabot::DependencyFile.new(name: ".yarnrc.yml", content: yaml)
    )
  end

  sig { returns(String) }
  let(:yaml) do
    <<~YAML
      npmScopes:
        acme:
          npmRegistryServer: { unexpected: value }
        other:
          npmRegistryServer: " https://example.com/a b/ "
    YAML
  end

  it "reports only the malformed server in the requested scope" do
    expect { finder.registry_from_rc("@acme/pkg") }
      .to raise_error(TypeError, "/.yarnrc.yml: npmScopes.acme.npmRegistryServer must be a string")
    expect(finder.registry_from_rc("@other/pkg")).to eq(" https://example.com/a b/ ")
  end

  context "with a non-mapping YAML root" do
    sig { returns(String) }
    let(:yaml) { "false" }

    it "reports the file instead of falling back to npm" do
      expect { finder.registry_from_rc("pkg") }.to raise_error(TypeError, "/.yarnrc.yml: root must be a mapping")
    end
  end

  it "skips invalid YAML when .npmrc already supplies the scoped registry" do
    configured = described_class.new(
      dependency: nil,
      credentials: [],
      npmrc_file: Dependabot::DependencyFile.new(name: ".npmrc", content: "@acme:registry=https://example.com/"),
      yarnrc_yml_file: Dependabot::DependencyFile.new(name: ".yarnrc.yml", content: "[")
    )

    expect(configured.registry_from_rc("@acme/pkg")).to eq("https://example.com/")
  end
end
