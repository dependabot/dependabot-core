# typed: false
# frozen_string_literal: true

# Sorbet cannot resolve the child-context-only version_string fixture.

require "spec_helper"
require "dependabot/composer/version"

RSpec.describe Dependabot::Composer::Version do
  subject(:version) { described_class.new(version_string) }

  describe "#to_s" do
    subject { version.to_s }

    context "with a non-prerelease" do
      let(:version_string) { "1.0.0" }

      it { is_expected.to eq "1.0.0" }
    end

    context "with a normal prerelease" do
      let(:version_string) { "1.0.0.pre1" }

      it { is_expected.to eq "1.0.0.pre1" }
    end

    context "with a PHP-style prerelease" do
      let(:version_string) { "1.0.0-pre1" }

      it { is_expected.to eq "1.0.0-pre1" }
    end
  end

  describe "#prerelease?" do
    %w(1.0.0-alpha1 1.0.0-beta.1 1.0.0-RC1 1.0.0b2 1.0.0-dev 1.0.0-RC1-dev 1.0.0-pre1).each do |prerelease|
      it "is true for #{prerelease}" do
        expect(described_class.new(prerelease)).to be_prerelease
      end
    end

    %w(1.0.0 2.4.4-p1 2.4.4-p10 1.0.0-patch1 1.0.0pl2 1.0.0-stable).each do |stable|
      it "is false for #{stable}" do
        expect(described_class.new(stable)).not_to be_prerelease
      end
    end
  end

  describe "#release" do
    it "drops pre-release and patch suffixes" do
      expect(described_class.new("2.4.4-p1").release.to_s).to eq("2.4.4")
      expect(described_class.new("2.4.4-RC1").release.to_s).to eq("2.4.4")
      expect(described_class.new("2.4.4").release.to_s).to eq("2.4.4")
    end
  end

  describe "#<=>" do
    # Same order as Composer\Semver\Comparator
    sorted_versions = %w(
      1.0.0-dev
      1.0.0-alpha1
      1.0.0-beta1-dev
      1.0.0-beta1
      1.0.0-beta2
      1.0.0-beta10
      1.0.0-RC1
      1.0.0-rc2
      1.0.0
      1.0.0-p1
      1.0.0-p2
      1.0.0-p10
      1.0.1
    )

    sorted_versions.combination(2).each do |lower, higher|
      it "sorts #{lower} before #{higher}" do
        expect(described_class.new(lower)).to be < described_class.new(higher)
        expect(described_class.new(higher)).to be > described_class.new(lower)
      end
    end

    [%w(1.0.0-RC1 1.0.0-rc1), %w(1.0.0-RC1 1.0.0RC1), %w(1.0 1.0.0.0), %w(1.0.0-p1 1.0.0-patch1)].each do |a, b|
      it "treats #{a} and #{b} as equal" do
        expect(described_class.new(a) <=> described_class.new(b)).to eq(0)
      end
    end

    it "falls back to the default order for versions Composer cannot parse" do
      expect(described_class.new("1.0.0-pre1")).to be < described_class.new("1.0.0")
    end
  end

  describe "compatibility with Gem::Requirement" do
    subject { requirement.satisfied_by?(version) }

    let(:requirement) { Gem::Requirement.new(">= 1.0.0") }

    context "with a valid version" do
      let(:version_string) { "1.0.0" }

      it { is_expected.to be(true) }
    end

    context "with an invalid version" do
      let(:version_string) { "0.9.0" }

      it { is_expected.to be(false) }
    end

    context "with a patch version as the upper bound" do
      let(:requirement) { Gem::Requirement.new("< 2.4.4-p10") }

      it "matches the unpatched release and earlier patches only" do
        expect(requirement).to be_satisfied_by(described_class.new("2.4.4"))
        expect(requirement).to be_satisfied_by(described_class.new("2.4.4-p9"))
        expect(requirement).not_to be_satisfied_by(described_class.new("2.4.4-p10"))
        expect(requirement).not_to be_satisfied_by(described_class.new("2.4.5"))
      end
    end

    context "with a valid prerelease version" do
      let(:version_string) { "1.1.0-pre" }

      it { is_expected.to be(true) }
    end
  end
end
