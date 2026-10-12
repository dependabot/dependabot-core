# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/ecosystem"
require "dependabot/flux_helmrelease/package_manager"

RSpec.describe Dependabot::FluxHelmrelease::FluxPackageManager do
  let(:package_manager) { described_class.new }

  describe "#initialize" do
    it "sets the name and version correctly" do
      expect(package_manager.name).to eq("flux")
      expect(package_manager.version.to_s).to eq("1.0.0")
    end
  end

  describe "#deprecated?" do
    it "returns always false" do
      expect(package_manager.deprecated?).to be false
    end
  end

  describe "#unsupported?" do
    it "returns always false" do
      expect(package_manager.unsupported?).to be false
    end
  end
end
