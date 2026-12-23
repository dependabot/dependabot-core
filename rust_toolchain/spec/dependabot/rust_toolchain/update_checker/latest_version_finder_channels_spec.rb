# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/rust_toolchain/update_checker/latest_version_finder"

RSpec.describe Dependabot::RustToolchain::UpdateChecker::LatestVersionFinder do
  extend T::Sig

  sig { params(current: String, versions: T::Array[String]).returns(T::Array[T.nilable(String)]) }
  def selected_versions(current, versions)
    dependency = Dependabot::Dependency.new(
      name: "rust",
      version: current,
      package_manager: "rust_toolchain",
      requirements: [{ file: "rust-toolchain.toml", requirement: current, groups: [], source: nil }]
    )
    finder = described_class.new(
      dependency: dependency, dependency_files: [], credentials: [], ignored_versions: [], security_advisories: []
    )
    releases = versions.map do |version|
      Dependabot::Package::PackageRelease.new(version: Dependabot::RustToolchain::Version.new(version))
    end
    allow(finder).to receive(:available_versions).and_return(releases)

    [finder.latest_version&.to_s, finder.lowest_security_fix_version&.to_s]
  end

  it "keeps the precision of the current pin for both latest and minimum updates" do
    releases = %w(1.73 1.73.0 1.74 1.75.1)

    expect(selected_versions("1.72", releases)).to eq(%w(1.74 1.73))
    expect(selected_versions("1.72.0", releases)).to eq(%w(1.75.1 1.73.0))
  end

  it "selects only dated releases of the same stability" do
    releases = %w(beta-2025-01-02 nightly-2025-02-01 nightly-2025-03-01 stable-2025-04-01)

    expect(selected_versions("nightly-2025-01-01", releases)).to eq(%w(nightly-2025-03-01 nightly-2025-02-01))
  end
end
