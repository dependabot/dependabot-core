# typed: false
# frozen_string_literal: true

require "spec_helper"
require "dependabot/credential"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/package/package_latest_version_finder"

# Define the stubbed PackageLatestVersionFinder
class StubPackageLatestVersionFinder < Dependabot::Package::PackageLatestVersionFinder
  def initialize(
    dependency:,
    dependency_files:,
    credentials:,
    ignored_versions:,
    raise_on_ignored:,
    security_advisories:,
    package_name:,
    cooldown_options:,
    releases:
  )
    super(
      dependency: dependency,
      dependency_files: dependency_files,
      credentials: credentials,
      ignored_versions: ignored_versions,
      raise_on_ignored: raise_on_ignored,
      security_advisories: security_advisories,
      cooldown_options: cooldown_options
    )
    @package_name = package_name
    @releases = releases
  end

  def cooldown_enabled?
    !!@cooldown_options
  end

  def package_details
    Dependabot::Package::PackageDetails.new(
      dependency: dependency,
      releases: @releases.map do |release|
        version = Dependabot::Version.new(release.fetch(:version))
        released_at = release[:released_at] ? Time.parse(release[:released_at].to_s) : nil
        yanked = release.fetch(:yanked, false)
        yanked_reason = release.fetch(:yanked_reason, nil)
        downloads = release.fetch(:downloads, nil)
        url = release.fetch(:url, nil)
        package_type = release.fetch(:package_type, nil)
        language = if release[:language]
                     Dependabot::Package::PackageLanguage.new(
                       name: release[:language].fetch(:name, ""),
                       version: release[:language].fetch(:version, nil)&.then { |v| TestVersion.new(v) },
                       requirement: release[:language].fetch(:requirement, nil)&.then do |r|
                         TestRequirement.new(r)
                       end
                     )
                   end

        Dependabot::Package::PackageRelease.new(
          version: version,
          released_at: released_at,
          yanked: yanked,
          yanked_reason: yanked_reason,
          downloads: downloads,
          url: url,
          package_type: package_type,
          language: language,
          tag: release.fetch(:tag, nil)
        )
      end
    )
  end
end

RSpec.describe Dependabot::Package::PackageLatestVersionFinder do
  let(:credentials) do
    [Dependabot::Credential.new(
      {
        "type" => "git_source",
        "host" => "github.com",
        "username" => "x-access-token",
        "password" => "token"
      }
    )]
  end

  let(:language_with_requirement) do
    {
      name: "dummy",
      version: "2.7.0",
      requirement: ">= 2.7.0"
    }
  end

  let(:language_no_requirement) do
    {
      name: "dummy",
      version: "2.7.0"
    }
  end

  let(:language_empty) do
    {}
  end

  let(:available_release_7_1_0) do # rubocop:disable Naming/VariableNumber
    {
      version: "7.1.0",
      released_at: "2023-01-01",
      yanked: true,
      yanked_reason: "security",
      downloads: 5,
      url: "https://example.com",
      package_type: "gem",
      language: language_with_requirement
    }
  end

  let(:available_release_7_2_0) do # rubocop:disable Naming/VariableNumber
    {
      version: "7.2.0",
      released_at: Time.now.strftime("%Y-%m-%d"),
      yanked: true,
      yanked_reason: "security",
      downloads: 5,
      url: "https://example.com",
      package_type: "gem",
      language: language_with_requirement
    }
  end

  let(:available_release_7_0_0_beta1) do
    {
      version: "7.0.0.beta1",
      released_at: "2023-01-01",
      yanked: false,
      yanked_reason: nil,
      downloads: 1,
      url: "https://example.com",
      package_type: "gem",
      language: language_with_requirement
    }
  end

  let(:available_release_7_0_0) do # rubocop:disable Naming/VariableNumber
    {
      version: "7.0.0",
      released_at: "2023-01-01",
      yanked: false,
      yanked_reason: nil,
      downloads: 1,
      url: "https://example.com",
      package_type: "gem",
      tag: "v7.0.0",
      language: language_with_requirement
    }
  end

  let(:available_release_6_1_4) do # rubocop:disable Naming/VariableNumber
    {
      version: "6.1.4",
      released_at: "2022-01-01",
      yanked: false,
      yanked_reason: nil,
      downloads: 2,
      url: "https://example.com",
      package_type: "gem",
      language: language_no_requirement
    }
  end

  let(:available_release_6_0_2) do # rubocop:disable Naming/VariableNumber
    {
      version: "6.0.2",
      yanked: false,
      yanked_reason: nil,
      downloads: 3,
      url: "https://example.com",
      package_type: "gem",
      language: language_empty
    }
  end

  let(:cooldown_enabled) { true }

  let(:available_release_6_0_0) do # rubocop:disable Naming/VariableNumber
    {
      version: "6.0.0",
      released_at: "2020-01-01",
      yanked: false,
      yanked_reason: nil,
      downloads: 4,
      url: "https://example.com",
      package_type: "gem",
      language: language_with_requirement
    }
  end

  let(:available_release_6_0_1) do # rubocop:disable Naming/VariableNumber
    {
      version: "6.0.1",
      released_at: Time.now.strftime("%Y-%m-%d"),
      yanked: false,
      yanked_reason: nil,
      downloads: 4,
      url: "https://example.com",
      package_type: "gem"
    }
  end

  let(:available_releases) do
    [
      available_release_7_2_0,
      available_release_7_0_0,
      available_release_7_1_0,
      available_release_6_1_4,
      available_release_6_0_2,
      available_release_6_0_1,
      available_release_6_0_0
    ]
  end

  let(:cooldown_options) do
    Dependabot::Package::ReleaseCooldownOptions.new(
      default_days: 7,
      semver_major_days: 10,
      semver_minor_days: 5,
      semver_patch_days: 2
    )
  end

  let(:finder) do
    StubPackageLatestVersionFinder.new(
      dependency: dependency,
      dependency_files: dependency_files,
      credentials: credentials,
      ignored_versions: ignored_versions,
      raise_on_ignored: raise_on_ignored,
      security_advisories: security_advisories,
      package_name: dependency_name,
      releases: available_releases,
      cooldown_options: cooldown_options
    )
  end
  let(:ignored_versions) { [] }
  let(:raise_on_ignored) { false }
  let(:security_advisories) { [] }
  let(:dependency_files) { [gemfile] }
  let(:gemfile) do
    Dependabot::DependencyFile.new(
      name: "Gemfile",
      content: <<~GEMFILE
        source "https://rubygems.org"
        gem "#{dependency_name}", ">= #{dependency_version}"
      GEMFILE
    )
  end
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: dependency_version,
      requirements: dependency_requirements,
      package_manager: "dummy"
    )
  end
  let(:dependency_name) { "rails" }
  let(:dependency_version) { "6.0.0" }
  let(:dependency_requirements) do
    [{
      file: "Gemfile",
      requirement: ">= #{dependency_version}",
      groups: [],
      source: nil
    }]
  end

  describe "#latest_version" do
    subject(:latest_version) { finder.latest_version }

    it { is_expected.to eq(TestVersion.new("7.0.0")) }

    context "when a release requires an unsupported language version" do
      subject(:latest_version) { finder.latest_version(language_version: TestVersion.new("2.6.0")) }

      let(:available_releases) { [available_release_7_0_0, available_release_6_1_4] }
      let(:cooldown_options) { nil }

      it "logs why the release was filtered out" do
        expect(Dependabot.logger).to receive(:info).with(
          /Filtered out rails 7\.0\.0 because dummy requirement >= 2\.7\.0 is not satisfied by dummy 2\.6\.0/
        )
        expect(Dependabot.logger).to receive(:info).with(/Filtered out 1 unsupported Language 2\.6\.0 versions/)

        expect(latest_version).to eq(TestVersion.new("6.1.4"))
      end
    end

    context "when all supported versions are ignored" do
      let(:ignored_versions) { ["7.0.0", "6.1.4", "6.0.2", "6.0.0"] }

      it { is_expected.to be_nil }
    end

    context "when versions contain prereleases" do
      let(:available_releases) do
        [
          available_release_7_0_0,
          available_release_7_0_0_beta1,
          available_release_6_1_4,
          available_release_6_0_2,
          available_release_6_0_0
        ]
      end

      it "ignores prerelease versions" do
        expect(latest_version).to eq(TestVersion.new("7.0.0"))
      end

      context "when prereleases are allowed" do
        before do
          allow(finder).to receive(:wants_prerelease?).and_return(true)
        end

        it "selects the highest prerelease version" do
          expect(latest_version).to eq(TestVersion.new("7.0.0"))
        end
      end
    end
  end

  describe "#latest_tag" do
    subject(:latest_tag) { finder.latest_tag }

    it "returns the tag of the latest release" do
      expect(latest_tag).to eq("v7.0.0")
    end

    context "when the latest release has no tag" do
      let(:available_releases) do
        [available_release_6_1_4, available_release_6_0_2, available_release_6_0_0]
      end

      it { is_expected.to be_nil }
    end

    context "when all supported versions are ignored" do
      let(:ignored_versions) { ["7.0.0", "6.1.4", "6.0.2", "6.0.0"] }

      it { is_expected.to be_nil }
    end

    context "when no releases are available" do
      let(:available_releases) { [] }

      it { is_expected.to be_nil }
    end
  end

  describe "#latest_release" do
    subject(:latest_release) { finder.latest_release }

    it "returns the latest non-yanked release" do
      expect(latest_release).to be_a(Dependabot::Package::PackageRelease)
      expect(latest_release.version).to eq(TestVersion.new("7.0.0"))
    end

    it "includes the tag from the release" do
      expect(latest_release.tag).to eq("v7.0.0")
    end

    context "when all supported versions are ignored" do
      let(:ignored_versions) { ["7.0.0", "6.1.4", "6.0.2", "6.0.0"] }

      it { is_expected.to be_nil }
    end

    context "when no releases are available" do
      let(:available_releases) { [] }

      it { is_expected.to be_nil }
    end
  end

  describe "#latest_version_with_no_unlock" do
    subject(:latest_version_with_no_unlock) { finder.latest_version_with_no_unlock }

    context "when no constraints are present" do
      it { is_expected.to eq(TestVersion.new("7.0.0")) }
    end

    context "with an exact version requirement" do
      let(:dependency_requirements) do
        [{ file: "Gemfile", requirement: "=6.0.2", groups: [], source: nil }]
      end

      it { is_expected.to eq(TestVersion.new("6.0.2")) }
    end

    context "with an upper bound restriction" do
      let(:dependency_requirements) do
        [{ file: "Gemfile", requirement: ">=6.0.0,<7.0.0", groups: [], source: nil }]
      end

      it { is_expected.to eq(TestVersion.new("6.1.4")) }
    end

    context "when ignored versions affect the latest selection" do
      let(:ignored_versions) { ["7.0.0"] }

      it { is_expected.to eq(TestVersion.new("6.1.4")) }
    end
  end

  describe "#lowest_security_fix_version" do
    subject(:lowest_security_fix_version) { finder.lowest_security_fix_version }

    let(:security_advisories) do
      [
        Dependabot::SecurityAdvisory.new(
          dependency_name: dependency_name,
          package_manager: "dummy",
          vulnerable_versions: ["<= 6.0.1"]
        )
      ]
    end

    it { is_expected.to eq(TestVersion.new("6.0.2")) }

    context "when no non-vulnerable versions exist" do
      let(:available_releases) do
        [available_release_6_0_0]
      end

      it { is_expected.to be_nil }
    end

    context "when fixed versions require a newer language version" do
      let(:available_releases) do
        [
          {
            version: "6.0.0",
            language: {
              name: "python",
              requirement: ">= 3.12.0"
            }
          },
          {
            version: "7.0.0",
            language: {
              name: "python",
              requirement: ">= 3.11.5"
            }
          }
        ]
      end

      it "exposes only the incompatible requirements for fixed versions" do
        finder.lowest_security_fix_version(language_version: TestVersion.new("3.10.22"))

        expect(finder.incompatible_language_requirements).to eq(
          ["rails 7.0.0 because python requirement >= 3.11.5 is not satisfied by python 3.10.22"]
        )
      end

      context "when the fixed version is ignored" do
        let(:ignored_versions) { ["7.0.0"] }

        it "does not report the ignored release as blocked by the language version" do
          finder.lowest_security_fix_version(language_version: TestVersion.new("3.10.22"))

          expect(finder.incompatible_language_requirements).to be_empty
        end
      end

      context "when the fixed version is below the current version" do
        let(:dependency_version) { "8.0.0" }

        it "does not report the lower release as blocked by the language version" do
          finder.lowest_security_fix_version(language_version: TestVersion.new("3.10.22"))

          expect(finder.incompatible_language_requirements).to be_empty
        end
      end
    end
  end

  describe "version filtering" do
    subject(:filtered_versions) { finder.send(:filter_ignored_versions, releases) }

    let(:r1) { Dependabot::Package::PackageRelease.new(version: TestVersion.new("7.0.0")) }
    let(:r2) { Dependabot::Package::PackageRelease.new(version: TestVersion.new("6.1.4")) }
    let(:r3) { Dependabot::Package::PackageRelease.new(version: TestVersion.new("6.0.2")) }
    let(:releases) { [r1, r2, r3] }

    context "when no ignored versions are specified" do
      let(:ignored_versions) { [] }

      it "returns all versions" do
        expect(filtered_versions).to eq(releases)
      end
    end

    context "when ignoring a specific version" do
      let(:ignored_versions) { ["7.0.0"] }

      it "removes the ignored version" do
        expect(filtered_versions).to eq([r2, r3])
      end
    end

    context "when ignoring all versions" do
      let(:ignored_versions) { ["7.0.0", "6.1.4", "6.0.2"] }

      it "returns an empty array" do
        expect(filtered_versions).to eq([])
      end
    end
  end

  describe "handling empty version lists" do
    let(:available_releases) { [] }

    it "returns nil for all version checks" do
      expect(finder.latest_version).to be_nil
      expect(finder.latest_version_with_no_unlock).to be_nil
      expect(finder.lowest_security_fix_version).to be_nil
    end
  end

  describe "#wants_prerelease?" do
    subject(:wants_prerelease) { finder.send(:wants_prerelease?) }

    # Minimal PEP 440 stub: post-releases are stable, a/b/rc/dev are pre-release.
    # Avoids coupling common specs to the Python ecosystem gem.
    let(:pep440_version_class) do
      Class.new(Dependabot::Version) do
        def self.correct?(version)
          version.to_s.match?(/\A[\d]+(?:\.[\d]+)*(?:\.?(?:a|b|rc|dev|post|rev|r)\d*)?\z/)
        end

        def prerelease?
          to_s.match?(/(?:a|b|rc|dev)\d*/)
        end
      end
    end

    let(:available_releases) { [] }
    let(:dependency_files) { [requirements_file] }
    let(:requirements_file) do
      Dependabot::DependencyFile.new(
        name: "requirements.txt",
        content: "dummy"
      )
    end

    let(:dependency) do
      Dependabot::Dependency.new(
        name: dependency_name,
        version: dependency_version,
        requirements: dependency_requirements,
        package_manager: "pep440_stub"
      )
    end

    before do
      allow(Dependabot::Utils).to receive(:version_class_for_package_manager).and_call_original
      allow(Dependabot::Utils).to receive(:requirement_class_for_package_manager).and_call_original

      allow(Dependabot::Utils).to receive(:version_class_for_package_manager)
        .with("pep440_stub")
        .and_return(pep440_version_class)
      allow(Dependabot::Utils).to receive(:requirement_class_for_package_manager)
        .with("pep440_stub")
        .and_return(Gem::Requirement)
    end

    context "when the current version is a stable release" do
      let(:dependency_version) { "2.0.0" }
      let(:dependency_requirements) do
        [{ file: "requirements.txt", requirement: "==2.0.0", groups: [], source: nil }]
      end

      it { is_expected.to be false }
    end

    context "when the current version is a pre-release" do
      let(:dependency_version) { "2.0.0a1" }
      let(:dependency_requirements) do
        [{ file: "requirements.txt", requirement: "==2.0.0a1", groups: [], source: nil }]
      end

      it { is_expected.to be true }
    end

    context "when the current version is a post-release (stable)" do
      let(:dependency_version) { "2.0.0.post1" }
      let(:dependency_requirements) do
        [{ file: "requirements.txt", requirement: ">=2.0.0.post1", groups: [], source: nil }]
      end

      it { is_expected.to be false }
    end

    context "when the current version is a rev-release (stable)" do
      let(:dependency_version) { "2.0.0.rev1" }
      let(:dependency_requirements) do
        [{ file: "requirements.txt", requirement: ">=2.0.0.rev1", groups: [], source: nil }]
      end

      it { is_expected.to be false }
    end

    context "when requirements reference a pre-release version" do
      let(:dependency_version) { "1.9.0" }
      let(:dependency_requirements) do
        [{ file: "requirements.txt", requirement: ">=1.9.0,<2.0.0rc1", groups: [], source: nil }]
      end

      it { is_expected.to be true }
    end

    context "when requirements reference a dev version" do
      let(:dependency_version) { "1.0.0" }
      let(:dependency_requirements) do
        [{ file: "requirements.txt", requirement: ">=1.0.0.dev0", groups: [], source: nil }]
      end

      it { is_expected.to be true }
    end

    context "when requirements are stable with no pre-release markers" do
      let(:dependency_version) { "1.0.0" }
      let(:dependency_requirements) do
        [{ file: "requirements.txt", requirement: ">=1.0.0,<2.0.0", groups: [], source: nil }]
      end

      it { is_expected.to be false }
    end

    context "when the requirement is empty" do
      let(:dependency_version) { "1.0.0" }
      let(:dependency_requirements) do
        [{ file: "requirements.txt", requirement: nil, groups: [], source: nil }]
      end

      it { is_expected.to be false }
    end

    context "when the dependency has no pinned version but requirements reference a pre-release" do
      let(:dependency_version) { nil }
      let(:dependency_requirements) do
        [{ file: "requirements.txt", requirement: ">=2.0.0b1", groups: [], source: nil }]
      end

      it { is_expected.to be true }
    end

    context "when the dependency has no pinned version and requirements are stable" do
      let(:dependency_version) { nil }
      let(:dependency_requirements) do
        [{ file: "requirements.txt", requirement: ">=1.0.0", groups: [], source: nil }]
      end

      it { is_expected.to be false }
    end

    context "with Gem::Version style (default version class)" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: dependency_version,
          requirements: dependency_requirements,
          package_manager: "dummy"
        )
      end

      context "when the current version has an alpha pre-release suffix" do
        let(:dependency_version) { "1.0.0.alpha" }
        let(:dependency_requirements) do
          [{ file: "Gemfile", requirement: "~> 1.0.0.alpha", groups: [], source: nil }]
        end

        it { is_expected.to be true }
      end

      context "when the current version is stable" do
        let(:dependency_version) { "1.0.0" }
        let(:dependency_requirements) do
          [{ file: "Gemfile", requirement: "~> 1.0", groups: [], source: nil }]
        end

        it { is_expected.to be false }
      end

      context "when requirement references a beta version" do
        let(:dependency_version) { nil }
        let(:dependency_requirements) do
          [{ file: "Gemfile", requirement: ">= 2.0.0.beta1", groups: [], source: nil }]
        end

        it { is_expected.to be true }
      end
    end
  end

  describe "cooldown fallback to current version" do
    let(:dependency_version) { "6.0.0" }

    context "when all versions are filtered by cooldown" do
      let(:available_releases) do
        [
          {
            version: "6.0.1",
            released_at: Time.now.strftime("%Y-%m-%d"),
            yanked: false
          }
        ]
      end

      let(:cooldown_options) do
        Dependabot::Package::ReleaseCooldownOptions.new(
          default_days: 365, # Very long cooldown to filter everything
          semver_major_days: 365,
          semver_minor_days: 365,
          semver_patch_days: 365
        )
      end

      it "falls back to the current version" do
        expect(finder.latest_version).to eq(TestVersion.new("6.0.0"))
      end

      it "logs the fallback" do
        expect(Dependabot.logger).to receive(:info)
          .with(/Filtered out 1 versions due to cooldown/)
        expect(Dependabot.logger).to receive(:info)
          .with(/All versions filtered by cooldown for rails, falling back to current version 6\.0\.0/)
        finder.latest_version
      end
    end

    context "when some versions pass cooldown" do
      let(:available_releases) do
        [
          {
            version: "6.0.2",
            released_at: (Time.now - (10 * 24 * 60 * 60)).strftime("%Y-%m-%d"), # 10 days ago
            yanked: false
          },
          {
            version: "6.0.1",
            released_at: Time.now.strftime("%Y-%m-%d"), # Today
            yanked: false
          }
        ]
      end

      let(:cooldown_options) do
        Dependabot::Package::ReleaseCooldownOptions.new(
          default_days: 7,
          semver_major_days: 7,
          semver_minor_days: 7,
          semver_patch_days: 7
        )
      end

      it "returns the version that passed cooldown" do
        expect(finder.latest_version).to eq(TestVersion.new("6.0.2"))
      end

      it "does not fall back to current version" do
        expect(Dependabot.logger).not_to receive(:info)
          .with(/falling back to current version/)
        finder.latest_version
      end
    end

    context "when cooldown is disabled" do
      let(:cooldown_options) { nil }

      let(:available_releases) do
        [
          {
            version: "6.0.1",
            released_at: Time.now.strftime("%Y-%m-%d"),
            yanked: false
          }
        ]
      end

      it "returns the latest version without fallback" do
        expect(finder.latest_version).to eq(TestVersion.new("6.0.1"))
      end
    end

    context "when a release date is unavailable" do
      let(:available_releases) do
        [{ version: "6.0.1", released_at: nil, yanked: false }]
      end

      it "allows the version and marks the dependency" do
        expect(finder.latest_version).to eq(TestVersion.new("6.0.1"))
        expect(dependency.metadata[:cooldown_date_unavailable]).to be(true)
      end

      context "when the dependency is excluded from cooldown" do
        let(:cooldown_options) do
          Dependabot::Package::ReleaseCooldownOptions.new(
            default_days: 7,
            exclude: [dependency_name]
          )
        end

        it "does not mark the dependency" do
          finder.latest_version

          expect(dependency.metadata).not_to include(:cooldown_date_unavailable)
        end
      end

      context "when the undated release is ignored" do
        let(:available_releases) do
          [
            { version: "6.0.2", released_at: "2023-01-01", yanked: false },
            { version: "6.0.1", released_at: nil, yanked: false }
          ]
        end
        let(:ignored_versions) { ["6.0.1"] }

        it "does not mark the dependency" do
          expect(finder.latest_version).to eq(TestVersion.new("6.0.2"))
          expect(dependency.metadata).not_to include(:cooldown_date_unavailable)
        end
      end

      context "when a newer selected release has a usable date" do
        let(:available_releases) do
          [
            { version: "6.0.2", released_at: "2023-01-01", yanked: false },
            { version: "6.0.1", released_at: nil, yanked: false }
          ]
        end

        it "does not mark the dependency" do
          expect(finder.latest_version).to eq(TestVersion.new("6.0.2"))
          expect(dependency.metadata).not_to include(:cooldown_date_unavailable)
        end
      end

      context "when a higher dated prerelease is filtered out" do
        let(:available_releases) do
          [
            { version: "7.0.0.beta1", released_at: "2023-01-01", yanked: false },
            { version: "6.0.1", released_at: nil, yanked: false }
          ]
        end

        it "marks the selected undated release" do
          expect(finder.latest_version).to eq(TestVersion.new("6.0.1"))
          expect(dependency.metadata[:cooldown_date_unavailable]).to be(true)
        end
      end

      context "when the effective cooldown is zero days" do
        let(:cooldown_options) do
          Dependabot::Package::ReleaseCooldownOptions.new(default_days: 0)
        end

        it "does not mark the dependency" do
          expect(finder.latest_version).to eq(TestVersion.new("6.0.1"))
          expect(dependency.metadata).not_to include(:cooldown_date_unavailable)
        end
      end
    end

    context "when dependency has no current version" do
      let(:dependency_version) { nil }

      let(:available_releases) do
        [
          {
            version: "6.0.1",
            released_at: Time.now.strftime("%Y-%m-%d"),
            yanked: false
          }
        ]
      end

      let(:cooldown_options) do
        Dependabot::Package::ReleaseCooldownOptions.new(
          default_days: 365,
          semver_major_days: 365,
          semver_minor_days: 365,
          semver_patch_days: 365
        )
      end

      it "returns nil when all versions filtered and no current version exists" do
        expect(finder.latest_version).to be_nil
      end

      it "does not attempt fallback" do
        expect(Dependabot.logger).not_to receive(:info)
          .with(/falling back to current version/)
        finder.latest_version
      end
    end

    context "when no releases are available" do
      let(:available_releases) { [] }

      let(:cooldown_options) do
        Dependabot::Package::ReleaseCooldownOptions.new(
          default_days: 7,
          semver_major_days: 7,
          semver_minor_days: 7,
          semver_patch_days: 7
        )
      end

      it "returns nil without attempting fallback" do
        expect(finder.latest_version).to be_nil
      end

      it "does not log fallback message" do
        expect(Dependabot.logger).not_to receive(:info)
          .with(/falling back to current version/)
        finder.latest_version
      end
    end
  end
end
