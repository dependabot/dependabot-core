# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/job"
require "dependabot/updater/group_dependency_selector"

RSpec.describe Dependabot::Updater::GroupDependencySelector do
  it "rejects a required companion owned by a more specific group" do
    pair = Dependabot::DependencyGroup.new(name: "pair", rules: { "patterns" => ["lib-*"] })
    child = Dependabot::DependencyGroup.new(name: "child", rules: { "patterns" => ["lib-child"] })
    dep = Dependabot::Dependency.new(
      name: "lib-child",
      package_manager: "pip",
      version: "2.0",
      previous_version: "1.0",
      requirements: []
    )
    source = instance_double(Dependabot::Source, directory: "/")
    job = instance_double(Dependabot::Job, source: source, ignore_conditions_for: [], allowed_update?: true)
    snapshot = instance_double(Dependabot::DependencySnapshot, groups: [pair, child])
    selector = described_class.new(group: pair, dependency_snapshot: snapshot)
    allow(Dependabot::Utils).to receive(:version_class_for_package_manager).with("pip").and_return(Dependabot::Version)

    expect(selector.eligible_group_update?(dep, job)).to be(false)
    allow(snapshot).to receive(:groups).and_return([pair])
    expect(selector.eligible_group_update?(dep, job)).to be(true)
  end
end
