# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/bun/metadata_finder"
require "dependabot/dependency"

RSpec.describe Dependabot::Bun::MetadataFinder do
  extend T::Sig

  sig { returns(Dependabot::Bun::MetadataFinder) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:finder) do
    dependency = Dependabot::Dependency.new(
      name: "demo",
      version: "2.0.0",
      package_manager: "bun",
      requirements: [{ file: "package.json", requirement: "^2", groups: [], source: nil }]
    )
    described_class.new(dependency: dependency, credentials: [])
  end

  describe "#source_url" do
    it "ignores malformed links after a valid repository" do
      stub_request(:get, "https://registry.npmjs.org/demo/latest")
        .to_return(body: '{"repository":"org/demo","bugs":42}')

      expect(finder.source_url).to eq("https://github.com/org/demo")
    end

    it "uses the shorthand from a legacy repository array even on a 404 response" do
      stub_request(:get, "https://registry.npmjs.org/demo/latest")
        .to_return(status: 404, body: '{"repository":["https://github.com/other/demo","org/demo"]}')

      expect(finder.source_url).to eq("https://github.com/org/demo")
    end

    it "stops before an older version with malformed links" do
      stub_request(:get, "https://registry.npmjs.org/demo/latest").to_return(status: 500)
      stub_request(:get, "https://registry.npmjs.org/demo")
        .to_return(body: '{"versions":{"1.0.0":{"bugs":42},"2.0.0":{"repository":"org/demo"}}}')

      expect(finder.source_url).to eq("https://github.com/org/demo")
    end
  end
end
