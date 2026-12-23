# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/bun/update_checker/latest_version_finder"

RSpec.describe Dependabot::Bun::UpdateChecker::PackageLatestVersionFinder do
  extend T::Sig

  sig { returns(Dependabot::Bun::UpdateChecker::PackageLatestVersionFinder) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:finder) do
    dependency = Dependabot::Dependency.new(name: "demo", version: "1.0.0", requirements: [], package_manager: "bun")
    described_class.new(
      dependency: dependency, dependency_files: [], credentials: [], ignored_versions: [], security_advisories: []
    )
  end

  it "propagates a dropped connection to the public registry" do
    allow(finder.package_fetcher).to receive(:custom_registry?).and_return(false)
    allow(finder.package_fetcher).to receive(:fetch).and_raise(Excon::Error::Socket.new(EOFError.new))

    expect { finder.latest_version_from_registry }.to raise_error(Excon::Error::Socket)
  end

  it "returns no security fix when a custom registry times out" do
    allow(finder.package_fetcher).to receive(:custom_registry?).and_return(true)
    allow(finder.package_fetcher).to receive(:fetch).and_raise(Excon::Error::Timeout)

    expect(finder.lowest_security_fix_version).to be_nil
  end
end
