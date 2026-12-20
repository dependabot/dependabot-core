# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/npm_and_yarn/metadata_finder"

RSpec.describe Dependabot::NpmAndYarn::MetadataFinder do
  extend T::Sig

  sig { returns(Dependabot::NpmAndYarn::MetadataFinder) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:finder) do
    dependency = Dependabot::Dependency.new(
      name: "demo",
      version: "2.0.0",
      previous_version: "1.0.0",
      package_manager: "npm_and_yarn",
      requirements: [{ file: "package.json", requirement: "^2", groups: [], source: nil }]
    )
    described_class.new(dependency: dependency, credentials: [])
  end

  it "reports the selected URL field without including its value" do
    stub_request(:get, "https://registry.npmjs.org/demo/latest").to_return(body: '{"repository":{"url":42}}')

    expect { finder.source_url }.to raise_error(TypeError, "repository.url must be a string")
  end

  it "stops at the first shorthand repository without reading later fields or fetching history" do
    stub_request(:get, "https://registry.npmjs.org/demo/latest")
      .to_return(body: '{"repository":["https://github.com/first/repo","org/demo"],"bugs":42}')

    expect(finder.source_url).to eq("https://github.com/org/demo")
  end

  it "finds a newer repository despite a malformed older release" do
    stub_request(:get, "https://registry.npmjs.org/demo/latest").to_return(status: 500)
    stub_request(:get, "https://registry.npmjs.org/demo")
      .to_return(body: '{"versions":{"1.0.0":"unavailable","2.0.0":{"repository":"org/demo"}}}')

    expect(finder.source_url).to eq("https://github.com/org/demo")
  end

  it "uses one listing for notices without reading unrelated scripts or links" do
    stub_request(:get, "https://registry.npmjs.org/demo").to_return(body: <<~JSON)
      {
        "versions": {
          "1.0.0": {"dist":{"attestations":{}}, "_npmUser":{"name":"old"}},
          "2.0.0": {"scripts":{"test":42,"install":"build"}, "_npmUser":{"name":"new"}, "repository":42}
        },
        "time":{"1.0.0":"2025-01-01","2.0.0":"2025-02-01"}
      }
    JSON

    expect(finder.install_script_changes).to include("adds `install`")
    expect(finder.attestation_changes).to include("no provenance attestation")
    expect(finder.maintainer_changes).to include("npmjs.com/~new")
    expect(WebMock).to have_requested(:get, "https://registry.npmjs.org/demo").once
  end
end
