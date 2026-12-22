# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/package/npm_registry_metadata"

RSpec.describe Dependabot::Package::NpmRegistryMetadata do
  it "ignores non-strings in legacy arrays and falls back to the first string" do
    listing = described_class.from_json('{"repository":[null,{}, "https://github.com/org/demo", "other"]}')
    expect(listing.repository_url).to eq("https://github.com/org/demo")
  end

  it "does not read a directory for a link without a URL" do
    listing = described_class.from_json('{"repository":{"directory":42},"homepage":"org/demo"}')
    expect(listing.source&.url).to eq("https://github.com/org/demo")
  end

  it "does not infer a package directory from a homepage pointing to a file" do
    listing = described_class.from_json('{"homepage":"https://github.com/org/demo/blob/main/docs/README.md"}')
    expect(listing.source&.url_with_directory).to eq("https://github.com/org/demo")
  end

  it "does not infer a package directory from a legacy repository array" do
    listing = described_class.from_json('{"repository":["https://github.com/org/demo/blob/main/docs/README.md"]}')
    expect(listing.source&.url_with_directory).to eq("https://github.com/org/demo")
  end

  it "uses the explicit package directory instead of the path in the URL" do
    listing = described_class.from_json(<<~JSON)
      {"repository":{"url":"https://github.com/org/demo/blob/main/docs/README.md","directory":"packages/demo"}}
    JSON
    expect(listing.source&.url_with_directory).to eq("https://github.com/org/demo/tree/main/packages/demo")
  end

  it "reads only the selected version and script fields" do
    listing = described_class.from_json(<<~JSON)
      {"versions":{"old":{"deprecated":"yes","scripts":42},"1.0.0":{"scripts":{"test":42,"install":"build"}}}}
    JSON

    expect(listing.versions.map(&:first)).to eq(["1.0.0"])
    release = listing.versions.fetch(0).last
    expect(release.scripts(["install"])).to eq("install" => "build")
    expect { release.scripts(["test"]) }.to raise_error(TypeError, "scripts.test must be a string")
  end

  it "checks the releaser independently of the release timestamps" do
    listing = described_class.from_json('{"_npmUser":{"name":"org"},"time":{"1.0":42}}')
    expect(listing.releaser).to eq("org")
    expect { listing.timestamp("1.0") }.to raise_error(TypeError, "time.1.0 must be a string")
  end
end
