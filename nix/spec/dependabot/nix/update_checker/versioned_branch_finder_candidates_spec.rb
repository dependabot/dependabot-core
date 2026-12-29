# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/nix/update_checker/versioned_branch_finder"

RSpec.describe Dependabot::Nix::UpdateChecker::VersionedBranchFinder do
  it "returns the newest valid branch and its own revision even when a higher month is invalid" do
    refs = [
      Dependabot::GitRef.new(name: "release-25.11", commit_sha: "aaa111", ref_type: Dependabot::RefType::Head),
      Dependabot::GitRef.new(name: "release-25.13", commit_sha: "bbb222", ref_type: Dependabot::RefType::Head),
      Dependabot::GitRef.new(name: "release-25.05", commit_sha: "ccc333", ref_type: Dependabot::RefType::Head)
    ]
    fetcher = instance_double(Dependabot::GitMetadataFetcher, refs_for_upload_pack: refs)
    allow(Dependabot::GitMetadataFetcher).to receive(:new).and_return(fetcher)
    dependency = Dependabot::Dependency.new(
      name: "demo",
      version: "abc123",
      package_manager: "nix",
      requirements: [{
        file: "flake.lock", requirement: nil, groups: [],
        source: { type: "git", url: "https://github.com/example/demo", ref: "release-24.11" }
      }]
    )
    finder = described_class.new(current_ref: "release-24.11", dependency: dependency, credentials: [])

    expect(finder.latest_versioned_branch).to eq(branch: "release-25.11", commit_sha: "aaa111")
  end
end
