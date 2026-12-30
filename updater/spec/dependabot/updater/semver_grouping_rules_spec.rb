# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/job"
require "dependabot/update_checkers/base"
require "dependabot/updater/semver_grouping_rules"
require "support/dummy_package_manager/version"

RSpec.describe Dependabot::Updater::SemverGroupingRules do
  subject(:rules) { described_class.new(job: instance_double(Dependabot::Job, package_manager: "dummy")) }

  describe "#allow_grouping? when the current version is a pre-release" do
    [
      # current version, latest version, group update-types, allowed
      ["1.2.3-beta.0", "1.2.3", %w(minor patch), true],
      ["1.2.3-beta.0", "1.2.3", %w(major minor), false],
      ["1.2.3-beta.0", "1.2.3-beta.1", %w(patch), true],
      ["1.2.3-beta.1", "1.2.3-beta.0", %w(major minor patch), false],
      ["1.2.3-beta.0", "2.0.0", %w(minor patch), false],
      ["1.2.3", "1.2.3.1", %w(major minor patch), false]
    ].each do |current, latest, update_types, allowed|
      it "returns #{allowed} from #{current} to #{latest} for update-types #{update_types.join(', ')}" do
        group = Dependabot::DependencyGroup.new(
          name: "group",
          rules: { "patterns" => ["*"], "update-types" => update_types }
        )
        dependency = Dependabot::Dependency.new(
          name: "dummy-pkg-a",
          version: current,
          requirements: [],
          package_manager: "dummy"
        )
        checker = instance_double(
          Dependabot::UpdateCheckers::Base,
          latest_version: DummyPackageManager::Version.new(latest)
        )

        expect(rules.allow_grouping?(group, dependency, checker) { :own }).to be(allowed)
      end
    end
  end
end
