# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/npm_and_yarn/registry_helper"

RSpec.describe Dependabot::NpmAndYarn::RegistryHelper do
  extend T::Sig

  sig { params(content: String).returns(Dependabot::NpmAndYarn::RegistryHelper) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  def with_yarn_config(content)
    file = Dependabot::DependencyFile.new(name: ".yarnrc.yml", directory: "/app", content: content)
    described_class.new({ yarnrc_yml: file }, [])
  end

  it "does not read malformed scopes when the global registry is present" do
    helper = with_yarn_config("npmRegistryServer: https://global.example/\nnpmScopes: 42")

    expect(helper.registry_url).to eq("https://global.example")
  end

  it "reports an invalid scopes mapping only when needed" do
    expect { with_yarn_config("npmScopes: 42").registry_url }
      .to raise_error(TypeError, "/app/.yarnrc.yml: npmScopes must be a mapping")
  end

  it "keeps the first registry and token independently when the global registry is null" do
    helper = with_yarn_config(<<~YAML)
      npmRegistryServer: null
      npmScopes:
        ignored: false
        first:
          npmRegistryServer: https://first.example/
        second:
          npmRegistryServer: https://second.example/
          npmAuthToken: ${NPM_TOKEN}
        unused:
          npmAuthToken: 42
    YAML

    expect(helper.find_corepack_env_variables).to include(
      "COREPACK_NPM_REGISTRY" => "https://first.example", "COREPACK_NPM_TOKEN" => "${NPM_TOKEN}"
    )
  end

  it "identifies a malformed token without printing its value" do
    helper = with_yarn_config("npmRegistryServer: https://global.example/\nnpmAuthToken: 42")

    expect { helper.find_corepack_env_variables }
      .to raise_error(TypeError, "/app/.yarnrc.yml: npmAuthToken must be a string")
  end
end
