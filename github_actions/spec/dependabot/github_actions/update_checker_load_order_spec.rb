# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"
require "dependabot/github_actions/update_checker"

RSpec.describe Dependabot::GithubActions::UpdateChecker do
  it "loads finder_cache in a fresh Ruby process" do
    path = "dependabot/github_actions/update_checker/finder_cache"
    _stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-w", "-e", "require '#{path}'")

    expect(status.success?).to be(true), stderr
    expect(stderr).not_to match(%r{circular require considered harmful - .*/finder_cache\.rb})
  end

  it "loads git_date_lookup in a fresh Ruby process" do
    path = "dependabot/github_actions/update_checker/latest_version_finder/git_date_lookup"
    _stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-w", "-e", "require '#{path}'")

    expect(status.success?).to be(true), stderr
    expect(stderr).not_to match(%r{circular require considered harmful - .*/git_date_lookup\.rb})
  end

  it "loads ref_downgrade_protection in a fresh Ruby process" do
    path = "dependabot/github_actions/update_checker/ref_downgrade_protection"
    _stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-w", "-e", "require '#{path}'")

    expect(status.success?).to be(true), stderr
    expect(stderr).not_to match(%r{circular require considered harmful - .*/ref_downgrade_protection\.rb})
  end

  it "loads the latest version finder without a circular require of its date helper" do
    path = "dependabot/github_actions/update_checker/latest_version_finder"
    _stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-w", "-e", "require '#{path}'")

    expect(status.success?).to be(true), stderr
    expect(stderr).not_to match(%r{circular require considered harmful - .*/latest_version_finder/git_date_lookup\.rb})
  end
end
