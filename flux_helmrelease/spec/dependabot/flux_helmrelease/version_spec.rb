# typed: false
# frozen_string_literal: true

require "spec_helper"
require "dependabot/flux_helmrelease/version"

RSpec.describe Dependabot::FluxHelmrelease::Version do
  describe ".correct?" do
    it "accepts chart versions" do
      %w(1 1.2 1.2.3 v1.2.3 1.2.3-rc.1 1.2.3+build.5 1.2.3-rc.1+build.5).each do |version|
        expect(described_class.correct?(version)).to be(true), version
      end
    end

    it "rejects ranges and placeholders" do
      [nil, "", "*", "1.x", ">=1.0.0", "^1.2.3", "~1.2", "1.0.0 - 2.0.0", "${VERSION}", "latest"].each do |version|
        expect(described_class.correct?(version)).to be(false), version.inspect
      end
    end
  end

  describe "#to_s" do
    it "returns the version as written" do
      expect(described_class.new("v1.2.3").to_s).to eq("v1.2.3")
      expect(described_class.new("1.2.3-rc.1").to_s).to eq("1.2.3-rc.1")
      expect(described_class.new("1.2.3+build.5").to_s).to eq("1.2.3+build.5")
    end
  end

  describe "#<=>" do
    def version(string) = described_class.new(string)

    it "orders pre-releases before the release" do
      expect(version("7.0.0-rc.1")).to be < version("7.0.0")
      expect(version("7.0.0-rc.1")).to be > version("6.9.9")
      expect(version("7.0.0-rc.1")).to be_prerelease
    end

    it "ignores a v prefix and build metadata" do
      expect(version("v1.2.3")).to eq(version("1.2.3"))
      expect(version("1.2.3+build.5")).to eq(version("1.2.3"))
    end
  end
end
