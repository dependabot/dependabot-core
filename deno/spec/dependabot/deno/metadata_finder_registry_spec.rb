# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/deno/metadata_finder"
require "dependabot/dependency"

RSpec.describe Dependabot::Deno::MetadataFinder do
  extend T::Sig

  sig { returns(Dependabot::Deno::MetadataFinder) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:finder) do
    dependency = Dependabot::Dependency.new(
      name: "demo",
      version: "2.0.0",
      previous_version: "1.0.0",
      package_manager: "deno",
      requirements: [{ file: "deno.json", requirement: "^2", groups: ["imports"], source: { type: "npm" } }]
    )
    described_class.new(dependency: dependency, credentials: [])
  end

  it "keeps the npm link without reading private repository content" do
    stub_request(:get, "https://registry.npmjs.org/demo").to_return(body: '{"repository":"org/demo"}')
    stub_request(:get, "https://api.github.com/repos/org/demo")
      .to_return(body: '{"private":true}', headers: { "Content-Type" => "application/json" })

    expect(finder.source_url).to eq("https://github.com/org/demo")
    expect(finder.upgrade_guide_text).to be_nil
    expect(WebMock).not_to have_requested(:get, %r{\Ahttps://api.github.com/repos/org/demo/})
  end

  describe "#source_url" do
    it "reads a legacy repository array from the top-level npm response" do
      stub_request(:get, "https://registry.npmjs.org/demo")
        .to_return(body: '{"repository":[null,"org/demo"],"versions":{"2.0.0":{"repository":"other/demo"}}}')

      expect(finder.source_url).to eq("https://github.com/org/demo")
    end

    it "does not substitute a homepage for a missing repository" do
      stub_request(:get, "https://registry.npmjs.org/demo").to_return(body: '{"homepage":"https://github.com/org/demo"}')

      expect(finder.source_url).to be_nil
    end

    it "ignores a non-object response" do
      stub_request(:get, "https://registry.npmjs.org/demo").to_return(body: '"Not Found"')

      expect(finder.source_url).to be_nil
    end
  end
end
