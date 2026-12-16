# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/bun/requirement"
require "dependabot/bun/update_checker"
require "dependabot/security_advisory"

RSpec.describe Dependabot::Bun::UpdateChecker do
  before do
    stub_request(:get, "https://registry.npmjs.org/etag").to_return(body: fixture("npm_responses", "etag.json"))
    stub_request(:head, "https://registry.npmjs.org/etag/-/etag-1.7.0.tgz").to_return(status: 200)
  end

  it "preserves the original requirements and absent previous version of a peer" do
    target = Dependabot::Dependency.new(
      name: "etag",
      version: "1.0.0",
      package_manager: "bun",
      requirements: [{ file: "package.json", requirement: "^1.0.0", groups: ["dependencies"], source: nil }]
    )
    peer = Dependabot::Dependency.new(
      name: "peer",
      version: nil,
      package_manager: "bun",
      requirements: [{ file: "package.json", requirement: "^2.0.0", groups: ["dependencies"], source: nil }]
    )
    resolver = instance_double(
      Dependabot::Bun::UpdateChecker::VersionResolver,
      latest_version_resolvable_with_full_unlock?: true,
      dependency_updates_from_full_unlock: [
        { dependency: target, version: Gem::Version.new("1.7.0"), previous_version: "1.0.0" },
        { dependency: peer, version: Gem::Version.new("2.1.0"), previous_version: nil }
      ]
    )
    allow(Dependabot::Bun::UpdateChecker::VersionResolver).to receive(:new).and_return(resolver)
    checker = described_class.new(
      dependency: target, dependency_files: project_dependency_files("javascript/no_lockfile"), credentials: []
    )

    updates = checker.updated_dependencies(requirements_to_unlock: :all)

    expect(updates.map(&:name)).to eq(%w(etag peer))
    expect(updates.map(&:version)).to eq(%w(1.7.0 2.1.0))
    expect(updates.fetch(1).previous_version).to be_nil
    expect(updates.fetch(1).previous_requirements).to eq(peer.requirements)
  end

  it "reports a removed transitive dependency before the parent that fixes it" do
    target = Dependabot::Dependency.new(name: "etag", version: "1.0.0", package_manager: "bun", requirements: [])
    advisory = Dependabot::SecurityAdvisory.new(
      dependency_name: "etag",
      package_manager: "bun",
      vulnerable_versions: [Dependabot::Bun::Requirement.new("<1.2.1")],
      safe_versions: [">=1.2.1"]
    )
    audit = Dependabot::UpdateCheckers::VulnerabilityAudit.from_object(
      "dependency_name" => "etag",
      "fix_available" => true,
      "target_version" => nil,
      "top_level_ancestors" => ["fetch-factory"],
      "fix_updates" => [
        { "dependency_name" => "fetch-factory", "current_version" => "0.0.1", "target_version" => "0.0.2" }
      ]
    )
    auditor = instance_double(Dependabot::Bun::UpdateChecker::VulnerabilityAuditor, audit: audit)
    allow(Dependabot::Bun::UpdateChecker::VulnerabilityAuditor).to receive(:new).and_return(auditor)
    checker = described_class.new(
      dependency: target,
      dependency_files: project_dependency_files("javascript/no_lockfile"),
      credentials: [],
      security_advisories: [advisory]
    )

    updates = checker.updated_dependencies(requirements_to_unlock: :all)

    expect(updates.map(&:name)).to eq(%w(etag fetch-factory))
    expect(updates.map(&:version)).to eq([nil, "0.0.2"])
    expect(updates.fetch(0).removed?).to be(true)
    expect(updates.fetch(0).metadata).to include(information_only: true)
  end
end
