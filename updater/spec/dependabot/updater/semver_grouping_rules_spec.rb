# typed: false
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_group"
require "dependabot/job"
require "dependabot/update_checkers/base"
require "dependabot/updater/semver_grouping_rules"
require "support/dummy_package_manager/version"

RSpec.describe Dependabot::Updater::SemverGroupingRules do
  subject(:rules) { described_class.new(job: job) }

  let(:job) { instance_double(Dependabot::Job, package_manager: "dummy") }
  let(:group) do
    Dependabot::DependencyGroup.new(
      name: "minor-and-patch",
      rules: { "patterns" => ["*"], "update-types" => %w(minor patch) }
    )
  end
  let(:dependency) do
    Dependabot::Dependency.new(
      name: "types-networkx",
      version: current_version,
      requirements: [],
      package_manager: "dummy"
    )
  end
  let(:checker) { instance_double(Dependabot::UpdateCheckers::Base, latest_version: latest_version) }

  def allow_grouping?
    rules.allow_grouping?(group, dependency, checker) { :own }
  end

  context "when only the fourth segment changes" do
    let(:current_version) { "3.6.1.20261024" }
    let(:latest_version) { "3.6.1.20261122" }

    it "allows grouping as a patch update" do
      expect(allow_grouping?).to be(true)
    end
  end

  context "when the group only allows minor updates and only the fourth segment changes" do
    let(:group) do
      Dependabot::DependencyGroup.new(
        name: "minor-only",
        rules: { "patterns" => ["*"], "update-types" => ["minor"] }
      )
    end
    let(:current_version) { "3.6.1.20261024" }
    let(:latest_version) { "3.6.1.20261122" }

    it "does not allow grouping" do
      expect(allow_grouping?).to be(false)
    end
  end

  context "when the fourth segment decreases" do
    let(:current_version) { "3.6.1.20261122" }
    let(:latest_version) { "3.6.1.20261024" }

    it "does not allow grouping" do
      expect(allow_grouping?).to be(false)
    end
  end

  context "when the patch segment changes" do
    let(:current_version) { "3.6.1" }
    let(:latest_version) { "3.6.2" }

    it "allows grouping as a patch update" do
      expect(allow_grouping?).to be(true)
    end
  end
end
