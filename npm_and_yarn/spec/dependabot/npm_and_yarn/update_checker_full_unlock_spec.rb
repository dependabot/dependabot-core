# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/npm_and_yarn/update_checker"

RSpec.describe Dependabot::NpmAndYarn::UpdateChecker do
  it "keeps the resolver order, sources and previous requirements on a full unlock" do
    target = Dependabot::Dependency.new(
      name: "etag",
      version: "1.0.0",
      package_manager: "npm_and_yarn",
      requirements: [{ file: "package.json", requirement: "^1.0.0", groups: ["dependencies"], source: nil }]
    )
    source = { type: "registry", url: "https://example.com" }
    peer = Dependabot::Dependency.new(
      name: "peer",
      version: nil,
      package_manager: "npm_and_yarn",
      requirements: [{ file: "package.json", requirement: "^2.0.0", groups: ["dependencies"], source: source }]
    )
    stub_request(:get, "https://registry.npmjs.org/etag").to_return(body: fixture("npm_responses", "etag.json"))
    stub_request(:head, "https://registry.npmjs.org/etag/-/etag-1.7.0.tgz").to_return(status: 200)
    resolver = instance_double(
      Dependabot::NpmAndYarn::UpdateChecker::VersionResolver,
      latest_version_resolvable_with_full_unlock?: true,
      dependency_updates_from_full_unlock: [
        { dependency: target, version: Gem::Version.new("1.7.0"), previous_version: Gem::Version.new("1.0.0") },
        { dependency: peer, version: "2.1.0", previous_version: nil }
      ]
    )
    allow(Dependabot::NpmAndYarn::UpdateChecker::VersionResolver).to receive(:new).and_return(resolver)
    checker = described_class.new(
      dependency: target, dependency_files: project_dependency_files("npm6/no_lockfile"), credentials: []
    )

    updates = checker.updated_dependencies(requirements_to_unlock: :all)

    expect(updates.map(&:name)).to eq(%w(etag peer))
    expect(updates.map(&:version)).to eq(%w(1.7.0 2.1.0))
    expect(updates.map(&:previous_version)).to eq(["1.0.0", nil])
    expect(updates.map(&:previous_requirements)).to eq([target.requirements, peer.requirements])
    expect(updates.fetch(1).requirements.fetch(0).source_hash).to eq(source)
  end
end
