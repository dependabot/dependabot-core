# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/flux_helmrelease/requirement"
require "dependabot/flux_helmrelease/version"

RSpec.describe Dependabot::FluxHelmrelease::Requirement do
  def version(string) = Dependabot::FluxHelmrelease::Version.new(string)

  describe ".requirements_array" do
    it "parses comma separated requirements" do
      requirement = described_class.requirements_array(">= 7.0.0, < 8").first

      expect(requirement).to be_satisfied_by(version("7.5.0"))
      expect(requirement).not_to be_satisfied_by(version("8.0.0"))
      expect(requirement).not_to be_satisfied_by(version("6.0.0"))
    end
  end

  describe "#satisfied_by?" do
    it "handles pre-releases and v-prefixed versions" do
      expect(described_class.new("< 7.0.0")).to be_satisfied_by(version("7.0.0-rc.1"))
      expect(described_class.new("= v1.2.3")).to be_satisfied_by(version("1.2.3"))
    end
  end

  it "rejects malformed requirements" do
    expect { described_class.new("^1.2.3") }.to raise_error(Gem::Requirement::BadRequirementError)
  end
end
