# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/package/yarn_registry_config"

RSpec.describe Dependabot::Package::YarnRegistryConfig do
  it "distinguishes an explicit null global registry from a missing setting" do
    missing = described_class.new({}, ".yarnrc.yml")
    configured = described_class.new({ "npmRegistryServer" => nil }, ".yarnrc.yml")

    expect(missing.global_registry_configured?).to be(false)
    expect(configured.global_registry_configured?).to be(true)
    expect(configured.global_registry).to be_nil
  end

  it "ignores a false scoped server but rejects a false global server when read" do
    config = described_class.new(
      { "npmRegistryServer" => false, "npmScopes" => { "org" => { "npmRegistryServer" => false } } },
      ".yarnrc.yml"
    )

    expect(config.scoped_registry("org")).to be_nil
    expect { config.global_registry }.to raise_error(TypeError, ".yarnrc.yml: npmRegistryServer must be a string")
  end

  it "checks only the requested scope and keeps empty URLs" do
    config = described_class.new(
      { "npmScopes" => { "valid" => { "npmRegistryServer" => "" }, "bad" => [] } },
      "nested/.yarnrc.yml"
    )

    expect(config.scoped_registry("valid")).to eq("")
    expect(config.scoped_registry("absent")).to be_nil
    expect { config.scoped_registry("bad") }
      .to raise_error(TypeError, "nested/.yarnrc.yml: npmScopes.bad must be a mapping")
  end
end
