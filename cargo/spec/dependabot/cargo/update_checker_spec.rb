# typed: true
# frozen_string_literal: true

require "spec_helper"

require "dependabot/cargo/update_checker"
require "dependabot/cargo/file_parser"
require "dependabot/cargo/file_updater"
require "dependabot/dependency_file"
require "dependabot/dependency"
require "dependabot/requirements_update_strategy"
require_common_spec "update_checkers/shared_examples_for_update_checkers"
require_relative "../../support/crates_index"

RSpec.describe Dependabot::Cargo::UpdateChecker do
  let(:dependency_version) { "0.1.38" }
  let(:dependency_name) { "time" }
  let(:requirements) do
    [{ file: "Cargo.toml", requirement: "0.1.12", groups: [], source: nil }]
  end
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: dependency_version,
      requirements: requirements,
      package_manager: "cargo"
    )
  end
  let(:lockfile_fixture_name) { "bare_version_specified" }
  let(:manifest_fixture_name) { "bare_version_specified" }
  let(:dependency_files) do
    [
      Dependabot::DependencyFile.new(
        name: "Cargo.toml",
        content: fixture("manifests", manifest_fixture_name)
      ),
      Dependabot::DependencyFile.new(
        name: "Cargo.lock",
        content: fixture("lockfiles", lockfile_fixture_name)
      )
    ]
  end
  let(:credentials) do
    [{
      "type" => "git_source",
      "host" => "github.com",
      "username" => "x-access-token",
      "password" => "token"
    }]
  end
  let(:requirements_update_strategy) { nil }
  let(:security_advisories) { [] }
  let(:raise_on_ignored) { false }
  let(:ignored_versions) { [] }
  let(:options) { {} }
  let(:update_cooldown) { nil }
  let(:checker) do
    described_class.new(
      dependency: dependency,
      dependency_files: dependency_files,
      credentials: credentials,
      ignored_versions: ignored_versions,
      options: options,
      raise_on_ignored: raise_on_ignored,
      security_advisories: security_advisories,
      requirements_update_strategy: requirements_update_strategy,
      update_cooldown: update_cooldown
    )
  end
  let(:crates_fixture_name) { "#{dependency_name}.json" }
  let(:crates_response) { fixture("crates_io_responses", crates_fixture_name) }
  let(:crates_index_url) { CratesIndex.url(dependency_name) }
  let(:crates_index_response) { CratesIndex.response_from_api(dependency_name, crates_response) }

  before do
    stub_request(:get, crates_index_url).to_return(status: 200, body: crates_index_response) if crates_response
  end

  it_behaves_like "an update checker"

  describe "#can_update?" do
    subject { checker.can_update?(requirements_to_unlock: :own) }

    context "when given an outdated dependency" do
      it { is_expected.to be_truthy }
    end

    context "when given an up-to-date dependency" do
      let(:dependency_version) { "0.1.40" }

      it { is_expected.to be_falsey }
    end
  end

  describe "#latest_version" do
    subject { checker.latest_version }

    it { is_expected.to eq(Gem::Version.new("0.1.40")) }

    context "when the latest version is being ignored" do
      let(:ignored_versions) { [">= 0.1.40, < 2.0"] }

      it { is_expected.to eq(Gem::Version.new("0.1.39")) }
    end

    context "with a git dependency" do
      let(:dependency_name) { "utf8-ranges" }
      let(:dependency_version) { "83141b376b93484341c68fbca3ca110ae5cd2708" }
      let(:requirements) do
        [{
          file: "Cargo.toml",
          requirement: nil,
          groups: ["dependencies"],
          source: {
            type: "git",
            url: "https://github.com/BurntSushi/utf8-ranges",
            branch: nil,
            ref: nil
          }
        }]
      end

      before do
        git_url = "https://github.com/BurntSushi/utf8-ranges.git"
        git_header = {
          "content-type" => "application/x-git-upload-pack-advertisement"
        }
        stub_request(:get, git_url + "/info/refs?service=git-upload-pack")
          .with(basic_auth: %w(x-access-token token))
          .to_return(
            status: 200,
            body: fixture("git", "upload_packs", "utf8-ranges"),
            headers: git_header
          )
      end

      it { is_expected.to eq("47afd3c09c6583afdf4083fc9644f6f64172c8f8") }

      context "with a version-like tag" do
        let(:dependency_version) { "d5094c7e9456f2965dec20de671094a98c6929c2" }
        let(:requirements) do
          [{
            file: "Cargo.toml",
            requirement: nil,
            groups: ["dependencies"],
            source: {
              type: "git",
              url: "https://github.com/BurntSushi/utf8-ranges",
              branch: nil,
              ref: "0.1.3"
            }
          }]
        end

        # The SHA of the next version tag
        it { is_expected.to eq("83141b376b93484341c68fbca3ca110ae5cd2708") }

        context "with a cooldown period configured" do
          let(:update_cooldown) do
            Dependabot::Package::ReleaseCooldownOptions.new(default_days: 90)
          end

          before do
            allow(checker.send(:git_commit_checker))
              .to receive(:refs_for_tag_with_detail)
              .and_return(
                [
                  Dependabot::GitTagWithDetail.new(tag: "0.1.3", release_date: "2018-01-02"),
                  Dependabot::GitTagWithDetail.new(
                    tag: "1.0.0",
                    release_date: Time.now.strftime("%Y-%m-%d")
                  )
                ]
              )
          end

          it "skips the version tag still within its cooldown window" do
            expect(checker.latest_version)
              .to eq("d5094c7e9456f2965dec20de671094a98c6929c2")
          end

          context "when there is no cooldown (e.g. a security update)" do
            let(:update_cooldown) { nil }

            it "uses the latest version tag" do
              expect(checker.latest_version)
                .to eq("83141b376b93484341c68fbca3ca110ae5cd2708")
            end
          end
        end
      end

      context "with a non-version tag" do
        let(:dependency_version) { "gitsha" }
        let(:requirements) do
          [{
            file: "Cargo.toml",
            requirement: nil,
            groups: ["dependencies"],
            source: {
              type: "git",
              url: "https://github.com/BurntSushi/utf8-ranges",
              branch: nil,
              ref: "something"
            }
          }]
        end

        it { is_expected.to eq(dependency_version) }
      end
    end

    context "with a git subdependency" do
      let(:manifest_fixture_name) { "git_subdependency" }
      let(:lockfile_fixture_name) { "git_subdependency" }

      let(:dependency_name) { "cranelift-bforest" }
      let(:dependency_version) { "ede366644f3777d43448367df1af86e52c21660b" }
      let(:requirements) { [] }
      let(:crates_response) { nil }

      it { is_expected.to be_nil }
    end

    context "with a path dependency" do
      let(:requirements) do
        [{
          file: "Cargo.toml",
          requirement: nil,
          groups: ["dependencies"],
          source: { type: "path" }
        }]
      end

      it { is_expected.to be_nil }
    end
  end

  describe "#lowest_security_fix_version" do
    subject(:lowest_security_fix_version) { checker.lowest_security_fix_version }

    it "finds the lowest available non-vulnerable version" do
      expect(lowest_security_fix_version).to eq(Gem::Version.new("0.1.39"))
    end

    context "with a security vulnerability" do
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "cargo",
            vulnerable_versions: [Dependabot::Cargo::Requirement.new("<= 0.1.39")]
          )
        ]
      end

      it "finds the lowest available non-vulnerable version" do
        expect(lowest_security_fix_version).to eq(Gem::Version.new("0.1.40"))
      end
    end
  end

  describe "#latest_resolvable_version" do
    subject(:latest_resolvable_version) { checker.latest_resolvable_version }

    it "delegates to VersionResolver" do
      expect(Dependabot::Cargo::UpdateChecker::VersionResolver)
        .to receive(:new)
        .and_call_original
      expect(checker.latest_resolvable_version)
        .to eq(Gem::Version.new("0.1.40"))
    end

    context "when the latest version is being ignored" do
      let(:ignored_versions) { [">= 0.1.40, < 2.0"] }

      it { is_expected.to eq(Gem::Version.new("0.1.39")) }
    end

    context "when all versions are being ignored" do
      let(:ignored_versions) { [">= 0"] }
      let(:raise_on_ignored) { true }

      it "raises an error" do
        expect { latest_resolvable_version }.to raise_error(Dependabot::AllVersionsIgnored)
      end
    end

    context "with a git dependency" do
      before do
        git_url = "https://github.com/BurntSushi/utf8-ranges.git"
        git_header = {
          "content-type" => "application/x-git-upload-pack-advertisement"
        }
        stub_request(:get, git_url + "/info/refs?service=git-upload-pack")
          .with(basic_auth: %w(x-access-token token))
          .to_return(
            status: 200,
            body: fixture("git", "upload_packs", "utf8-ranges"),
            headers: git_header
          )
      end

      let(:dependency_name) { "utf8-ranges" }
      let(:dependency_version) { "83141b376b93484341c68fbca3ca110ae5cd2708" }
      let(:manifest_fixture_name) { "git_dependency" }
      let(:lockfile_fixture_name) { "git_dependency" }
      let(:requirements) do
        [{
          file: "Cargo.toml",
          requirement: nil,
          groups: ["dependencies"],
          source: source
        }]
      end
      let(:source) do
        {
          type: "git",
          url: "https://github.com/BurntSushi/utf8-ranges",
          branch: nil,
          ref: nil
        }
      end

      it { is_expected.to eq("be9b8dfcaf449453cbf83ac85260ee80323f4f77") }

      context "with a tag" do
        let(:manifest_fixture_name) { "git_dependency_with_tag" }
        let(:lockfile_fixture_name) { "git_dependency_with_tag" }
        let(:dependency_version) { "d5094c7e9456f2965dec20de671094a98c6929c2" }
        let(:source) do
          {
            type: "git",
            url: "https://github.com/BurntSushi/utf8-ranges",
            branch: nil,
            ref: "0.1.3"
          }
        end

        # The SHA of the next version tag
        it { is_expected.to eq("83141b376b93484341c68fbca3ca110ae5cd2708") }
      end

      context "with an ssh URL" do
        let(:manifest_fixture_name) { "git_dependency_ssh" }
        let(:lockfile_fixture_name) { "git_dependency_ssh" }
        let(:source) do
          {
            type: "git",
            url: "ssh://git@github.com/BurntSushi/utf8-ranges",
            branch: nil,
            ref: nil
          }
        end

        it { is_expected.to eq("be9b8dfcaf449453cbf83ac85260ee80323f4f77") }
      end
    end

    context "with a git subdependency" do
      let(:manifest_fixture_name) { "git_subdependency" }
      let(:lockfile_fixture_name) { "git_subdependency" }

      let(:dependency_name) { "cranelift-bforest" }
      let(:dependency_version) { "ede366644f3777d43448367df1af86e52c21660b" }
      let(:requirements) { [] }
      let(:crates_response) { nil }

      it { is_expected.to be_nil }
    end
  end

  describe "#preferred_resolvable_version" do
    subject { checker.preferred_resolvable_version }

    it { is_expected.to eq(Gem::Version.new("0.1.40")) }

    context "with an insecure version" do
      let(:dependency_version) { "0.1.38" }
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "cargo",
            vulnerable_versions: [Dependabot::Cargo::Requirement.new("<= 0.1.38")]
          )
        ]
      end

      it { is_expected.to eq(Gem::Version.new("0.1.39")) }
    end
  end

  describe "#latest_resolvable_version_with_no_unlock" do
    subject { checker.send(:latest_resolvable_version_with_no_unlock) }

    let(:dependency_name) { "regex" }
    let(:dependency_version) { "0.1.41" }
    let(:requirements) do
      [{
        file: "Cargo.toml",
        requirement: "0.1.41",
        groups: ["dependencies"],
        source: nil
      }]
    end

    it { is_expected.to eq(Gem::Version.new("0.1.80")) }

    context "when the latest version is being ignored" do
      let(:ignored_versions) { [">= 0.1.60, < 2.0"] }

      it { is_expected.to eq(Gem::Version.new("0.1.59")) }
    end

    context "with a git dependency" do
      let(:dependency_name) { "utf8-ranges" }
      let(:dependency_version) { "83141b376b93484341c68fbca3ca110ae5cd2708" }
      let(:manifest_fixture_name) { "git_dependency" }
      let(:lockfile_fixture_name) { "git_dependency" }
      let(:requirements) do
        [{
          file: "Cargo.toml",
          requirement: nil,
          groups: ["dependencies"],
          source: source
        }]
      end
      let(:source) do
        {
          type: "git",
          url: "https://github.com/BurntSushi/utf8-ranges",
          branch: nil,
          ref: nil
        }
      end

      before do
        git_url = "https://github.com/BurntSushi/utf8-ranges.git"
        git_header = {
          "content-type" => "application/x-git-upload-pack-advertisement"
        }
        stub_request(:get, git_url + "/info/refs?service=git-upload-pack")
          .with(basic_auth: %w(x-access-token token))
          .to_return(
            status: 200,
            body: fixture("git", "upload_packs", "utf8-ranges"),
            headers: git_header
          )
      end

      it { is_expected.to eq("be9b8dfcaf449453cbf83ac85260ee80323f4f77") }

      context "with a tag" do
        let(:manifest_fixture_name) { "git_dependency_with_tag" }
        let(:lockfile_fixture_name) { "git_dependency_with_tag" }
        let(:dependency_version) { "d5094c7e9456f2965dec20de671094a98c6929c2" }
        let(:source) do
          {
            type: "git",
            url: "https://github.com/BurntSushi/utf8-ranges",
            branch: nil,
            ref: "0.1.3"
          }
        end

        it { is_expected.to eq(dependency_version) }
      end
    end

    context "with a path dependency" do
      let(:requirements) do
        [{
          file: "Cargo.toml",
          requirement: nil,
          groups: ["dependencies"],
          source: { type: "path" }
        }]
      end

      it { is_expected.to be_nil }
    end
  end

  describe "#updated_requirements" do
    it "delegates to the RequirementsUpdater" do
      expect(Dependabot::Cargo::UpdateChecker::RequirementsUpdater)
        .to receive(:new)
        .with(
          requirements: requirements,
          updated_source: nil,
          target_version: "0.1.40",
          update_strategy: Dependabot::RequirementsUpdateStrategy::BumpVersionsIfNecessary
        )
        .and_call_original
      # "0.1.12" (caret) already allows 0.1.40, so the requirement is left as-is.
      expect(checker.updated_requirements)
        .to eq(
          [{
            file: "Cargo.toml",
            requirement: "0.1.12",
            groups: [],
            source: nil
          }]
        )
    end

    context "with an insecure version" do
      let(:dependency_version) { "0.1.38" }
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "cargo",
            vulnerable_versions: [Dependabot::Cargo::Requirement.new("<= 0.1.38")]
          )
        ]
      end

      it "delegates to the RequirementsUpdater" do
        expect(Dependabot::Cargo::UpdateChecker::RequirementsUpdater)
          .to receive(:new)
          .with(
            requirements: requirements,
            updated_source: nil,
            target_version: "0.1.39",
            update_strategy: Dependabot::RequirementsUpdateStrategy::BumpVersionsIfNecessary
          )
          .and_call_original
        # "0.1.12" already allows the 0.1.39 fix, so only the lockfile changes.
        expect(checker.updated_requirements)
          .to eq(
            [{
              file: "Cargo.toml",
              requirement: "0.1.12",
              groups: [],
              source: nil
            }]
          )
      end
    end

    context "with string-keyed git source details" do
      let(:requirements) do
        [{
          file: "Cargo.toml",
          requirement: nil,
          groups: [],
          source: {
            "type" => "git",
            "url" => "https://github.com/BurntSushi/utf8-ranges",
            "ref" => "v1.0.0",
            "custom" => "preserved"
          }
        }]
      end
      let(:git_checker) { instance_double(Dependabot::GitCommitChecker) }

      before do
        allow(checker).to receive_messages(
          target_version: "v1.5.0",
          git_dependency?: true,
          latest_git_tag_is_resolvable?: true,
          git_commit_checker: git_checker
        )
        allow(git_checker).to receive_messages(
          pinned_ref_looks_like_version?: true,
          local_tag_for_latest_version: Dependabot::GitTagDetails.new(tag: "v1.5.0")
        )
      end

      it "preserves the source payload and key style" do
        source = checker.updated_requirements.first.source_hash

        expect(source).to include("ref" => "v1.5.0", "custom" => "preserved")
        expect(source).not_to have_key(:ref)
      end
    end
  end

  describe "#requirements_unlocked_or_can_be?" do
    subject { checker.requirements_unlocked_or_can_be? }

    it { is_expected.to be(true) }

    context "with the lockfile-only requirements update strategy set" do
      let(:requirements_update_strategy) { Dependabot::RequirementsUpdateStrategy::LockfileOnly }

      it { is_expected.to be(false) }
    end
  end

  describe "#requirements_update_strategy" do
    subject(:strategy) { checker.requirements_update_strategy }

    context "with no explicit strategy and a lockfile present" do
      it "defaults to BumpVersionsIfNecessary" do
        expect(strategy).to eq(Dependabot::RequirementsUpdateStrategy::BumpVersionsIfNecessary)
      end
    end

    context "with no explicit strategy and no lockfile" do
      let(:dependency_files) do
        [
          Dependabot::DependencyFile.new(
            name: "Cargo.toml",
            content: fixture("manifests", manifest_fixture_name)
          )
        ]
      end

      it "defaults to BumpVersionsIfNecessary" do
        expect(strategy).to eq(Dependabot::RequirementsUpdateStrategy::BumpVersionsIfNecessary)
      end
    end

    context "when an explicit strategy is passed" do
      let(:requirements_update_strategy) { Dependabot::RequirementsUpdateStrategy::LockfileOnly }

      it "honours the explicit strategy" do
        expect(strategy).to eq(Dependabot::RequirementsUpdateStrategy::LockfileOnly)
      end
    end
  end

  context "with multiple locked versions of a transitive dependency" do
    let(:manifest_fixture_name) { "multiple_locked_versions" }
    let(:lockfile_fixture_name) { "multiple_locked_versions" }
    let(:crates_response) { "{}" }
    let(:dependency) do
      Dependabot::Cargo::FileParser.new(dependency_files: dependency_files, source: nil)
                                   .parse
                                   .find { |candidate| candidate.name == "getrandom" }
    end

    before do
      latest_version_finder = instance_double(
        Dependabot::Cargo::UpdateChecker::LatestVersionFinder,
        latest_version: Dependabot::Cargo::Version.new("0.4.3"),
        lowest_security_fix_version: Dependabot::Cargo::Version.new("0.4.3")
      )
      allow(Dependabot::Cargo::UpdateChecker::LatestVersionFinder)
        .to receive(:new).and_return(latest_version_finder)
    end

    it "updates the newer compatible line without changing the older line" do
      updated_dependencies = checker.updated_dependencies(requirements_to_unlock: :own)

      expect(updated_dependencies.map { |candidate| [candidate.previous_version, candidate.version] })
        .to eq([["0.4.2", "0.4.3"]])
    end

    context "when every locked line is at its compatible ceiling" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "getrandom",
          version: "0.2.17",
          requirements: [],
          package_manager: "cargo",
          metadata: { all_versions: locked_versions }
        )
      end
      let(:locked_versions) do
        ["0.2.17", "0.4.3"].map do |version|
          Dependabot::Dependency.new(
            name: "getrandom",
            version: version,
            requirements: [],
            package_manager: "cargo",
            metadata: { cargo_package_source: "registry+https://github.com/rust-lang/crates.io-index" }
          )
        end
      end

      before do
        allow(Dependabot::Cargo::UpdateChecker::VersionResolver).to receive(:new) do |dependency:, **|
          instance_double(
            Dependabot::Cargo::UpdateChecker::VersionResolver,
            latest_resolvable_version: Dependabot::Cargo::Version.new(dependency.version)
          )
        end
      end

      it "is up to date when each line resolves to its current version" do
        expect(checker).to be_up_to_date
      end
    end

    context "when more than one locked line is independently updateable" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "getrandom",
          version: "0.2.16",
          requirements: [],
          package_manager: "cargo",
          metadata: { all_versions: locked_versions }
        )
      end
      let(:locked_versions) do
        ["0.2.16", "0.4.2"].map do |version|
          Dependabot::Dependency.new(
            name: "getrandom",
            version: version,
            requirements: [],
            package_manager: "cargo",
            metadata: { cargo_package_source: "registry+https://github.com/rust-lang/crates.io-index" }
          )
        end
      end

      before do
        allow(Dependabot::Cargo::UpdateChecker::VersionResolver).to receive(:new) do |dependency:, **|
          resolved_version = { "0.2.16" => "0.2.17", "0.4.2" => "0.4.3" }.fetch(dependency.version)
          instance_double(
            Dependabot::Cargo::UpdateChecker::VersionResolver,
            latest_resolvable_version: Dependabot::Cargo::Version.new(resolved_version)
          )
        end
      end

      it "returns an update for each exact locked package" do
        updated_dependencies = checker.updated_dependencies(requirements_to_unlock: :own)

        expect(updated_dependencies.map { |candidate| [candidate.previous_version, candidate.version] })
          .to eq([["0.2.16", "0.2.17"], ["0.4.2", "0.4.3"]])
      end

      context "when all updates for one locked line are ignored" do
        let(:raise_on_ignored) { true }

        before do
          allow(Dependabot::Cargo::UpdateChecker::LatestVersionFinder).to receive(:new) do |dependency:, **|
            finder = instance_double(Dependabot::Cargo::UpdateChecker::LatestVersionFinder)
            allow(finder).to receive(:lowest_security_fix_version)
              .and_return(Dependabot::Cargo::Version.new("0.4.3"))
            if dependency.version == "0.4.2"
              allow(finder).to receive(:latest_version).and_raise(Dependabot::AllVersionsIgnored)
            else
              allow(finder).to receive(:latest_version).and_return(Dependabot::Cargo::Version.new("0.2.17"))
            end
            finder
          end
        end

        it "updates the allowed line without leaking the ignored error" do
          updated_dependencies = checker.updated_dependencies(requirements_to_unlock: :own)

          expect(updated_dependencies.map { |candidate| [candidate.previous_version, candidate.version] })
            .to eq([["0.2.16", "0.2.17"]])
        end
      end

      context "when one line is at its ceiling and the other line's updates are all ignored" do
        let(:raise_on_ignored) { true }

        before do
          allow(Dependabot::Cargo::UpdateChecker::LatestVersionFinder).to receive(:new) do |dependency:, **|
            finder = instance_double(Dependabot::Cargo::UpdateChecker::LatestVersionFinder)
            if dependency.version == "0.4.2"
              allow(finder).to receive(:latest_version).and_raise(Dependabot::AllVersionsIgnored)
            else
              allow(finder).to receive(:latest_version).and_return(Dependabot::Cargo::Version.new("0.4.2"))
            end
            finder
          end
          allow(Dependabot::Cargo::UpdateChecker::VersionResolver).to receive(:new) do |dependency:, **|
            instance_double(
              Dependabot::Cargo::UpdateChecker::VersionResolver,
              latest_resolvable_version: Dependabot::Cargo::Version.new(dependency.version)
            )
          end
        end

        it "re-raises instead of reporting the dependency as current" do
          expect { checker.up_to_date? }.to raise_error(Dependabot::AllVersionsIgnored)
        end

        it "raises from the preflight probes the updater guards" do
          expect { checker.latest_version }.to raise_error(Dependabot::AllVersionsIgnored)
          expect { checker.lowest_security_fix_version }.to raise_error(Dependabot::AllVersionsIgnored)
        end
      end

      context "when all updates for every locked line are ignored" do
        let(:raise_on_ignored) { true }

        before do
          allow(Dependabot::Cargo::UpdateChecker::LatestVersionFinder).to receive(:new) do
            finder = instance_double(Dependabot::Cargo::UpdateChecker::LatestVersionFinder)
            allow(finder).to receive(:latest_version).and_raise(Dependabot::AllVersionsIgnored)
            finder
          end
        end

        it "re-raises so the ignored status is reported" do
          expect { checker.up_to_date? }.to raise_error(Dependabot::AllVersionsIgnored)
        end
      end

      context "when performing a security update" do
        let(:security_advisories) do
          [
            Dependabot::SecurityAdvisory.new(
              dependency_name: "getrandom",
              package_manager: "cargo",
              vulnerable_versions: [Dependabot::Cargo::Requirement.new(">= 0.4.0, < 0.4.3")]
            )
          ]
        end

        it "updates only vulnerable locked packages" do
          updated_dependencies = checker.updated_dependencies(requirements_to_unlock: :own)

          expect(updated_dependencies.map { |candidate| [candidate.previous_version, candidate.version] })
            .to eq([["0.4.2", "0.4.3"]])
        end

        context "when the advisory matches every locked line" do
          let(:security_advisories) do
            [
              Dependabot::SecurityAdvisory.new(
                dependency_name: "getrandom",
                package_manager: "cargo",
                vulnerable_versions: [
                  Dependabot::Cargo::Requirement.new(">= 0.2.0, < 0.2.17"),
                  Dependabot::Cargo::Requirement.new(">= 0.4.0, < 0.4.3")
                ]
              )
            ]
          end

          it "returns an update for every vulnerable locked line" do
            updated_dependencies = checker.updated_dependencies(requirements_to_unlock: :own)

            expect(updated_dependencies.map { |candidate| [candidate.previous_version, candidate.version] })
              .to eq([["0.2.16", "0.2.17"], ["0.4.2", "0.4.3"]])
          end
        end
      end
    end
  end

  context "with different ignore ranges for each locked version" do
    let(:dependency_name) { "getrandom" }
    let(:manifest_fixture_name) { "multiple_locked_versions" }
    let(:lockfile_fixture_name) { "multiple_locked_versions" }
    let(:dependency) do
      Dependabot::Cargo::FileParser.new(dependency_files: dependency_files, source: nil)
                                   .parse.find { |candidate| candidate.name == dependency_name }
    end
    let(:raise_on_ignored) { true }
    let(:ignored_versions) { ranges.fetch("0.2.17") }
    let(:options) { { cargo_ignored_versions_by_locked_version: ranges } }
    let(:ranges) do
      {
        "0.2.17" => Dependabot::Cargo::Version.new("0.2.17").ignored_patch_versions,
        "0.4.2" => Dependabot::Cargo::Version.new("0.4.2").ignored_patch_versions
      }
    end
    let(:versions) { %w(0.2.17 0.4.2 0.4.3) }
    let(:crates_response) do
      releases = versions.map do |num|
        { num:, yanked: false, created_at: num == "0.4.3" ? nil : "2024-01-01T00:00:00Z" }
      end
      { versions: releases }.to_json
    end
    let(:resolved) { { "0.2.17" => "0.2.17", "0.4.2" => "0.4.3" } }

    before do
      allow(Dependabot::Cargo::UpdateChecker::VersionResolver).to receive(:new) do |dependency:, **|
        instance_double(
          Dependabot::Cargo::UpdateChecker::VersionResolver,
          latest_resolvable_version: Dependabot::Cargo::Version.new(resolved.fetch(dependency.version)),
          locked_registry_source: nil
        )
      end
    end

    it "reports an ignored patch for the newer locked version during preflight" do
      expect { checker.latest_version }.to raise_error(Dependabot::AllVersionsIgnored)
    end

    context "when the dependency is locked at multiple stable major versions" do
      let(:dependency_name) { "syn" }
      let(:versions) { %w(1.0.109 2.0.119 2.1.0 3.0.9 3.0.10) }
      let(:resolved) { { "1.0.109" => "1.0.109", "2.0.119" => "2.1.0", "3.0.9" => "3.0.10" } }
      let(:ignored_versions) { ranges.fetch("1.0.109") }
      let(:ranges) do
        resolved.keys.to_h { |version| [version, Dependabot::Cargo::Version.new(version).ignored_patch_versions] }
      end
      let(:dependency) do
        attributes = { name: dependency_name, requirements: [], package_manager: "cargo" }
        source = "registry+https://github.com/rust-lang/crates.io-index"
        locked = resolved.keys.map do |version|
          Dependabot::Dependency.new(**attributes, version: version, metadata: { cargo_package_source: source })
        end
        Dependabot::Dependency.new(**attributes, version: "1.0.109", metadata: { all_versions: locked })
      end

      it "proposes the permitted minor update but ignores the patch update" do
        expect(checker.updated_dependencies(requirements_to_unlock: :own))
          .to contain_exactly(having_attributes(previous_version: "2.0.119", version: "2.1.0"))
      end
    end

    context "when a permitted breaking release hides an ignored compatible patch" do
      let(:versions) { super() + %w(0.2.18 0.5.0) }
      let(:resolved) { { "0.2.17" => "0.2.18", "0.4.2" => "0.5.0" } }

      it "only proposes the permitted update" do
        expect(checker).not_to be_up_to_date
        expect(checker.updated_dependencies(requirements_to_unlock: :own))
          .to contain_exactly(having_attributes(previous_version: "0.4.2", version: "0.5.0"))
      end

      it "resolves each locked version only once per unlock mode" do
        checker.latest_version
        expect(checker).not_to be_up_to_date
        %i(own none).each do |mode|
          expect(checker.can_update?(requirements_to_unlock: mode)).to be(true)
          expect(checker.updated_dependencies(requirements_to_unlock: mode).map(&:version)).to eq(["0.5.0"])
        end

        resolved.each_key do |version|
          expect(Dependabot::Cargo::UpdateChecker::VersionResolver).to have_received(:new)
            .with(hash_including(dependency: having_attributes(version: version))).twice
        end
      end

      context "when both locked versions resolve to ignored patches" do
        let(:resolved) { { "0.2.17" => "0.2.18", "0.4.2" => "0.4.3" } }

        it "reports ignored updates during preflight despite the unreachable major" do
          expect { checker.latest_version }.to raise_error(Dependabot::AllVersionsIgnored)
        end

        context "when ignored updates should not raise" do
          let(:raise_on_ignored) { false }

          it "does not propose either patch" do
            expect(checker).to be_up_to_date
            expect(checker.updated_dependencies(requirements_to_unlock: :own)).to be_empty
          end
        end
      end

      context "when only the older locked version has a permitted update" do
        let(:resolved) { { "0.2.17" => "0.5.0", "0.4.2" => "0.4.3" } }

        it "keeps the permitted update after preflight" do
          expect(checker.latest_version.to_s).to eq("0.5.0")
          expect(checker.updated_dependencies(requirements_to_unlock: :own))
            .to contain_exactly(having_attributes(previous_version: "0.2.17", version: "0.5.0"))
        end
      end
    end

    context "when breaking updates are ignored" do
      let(:ranges) do
        super().keys.to_h { |version| [version, Dependabot::Cargo::Version.new(version).ignored_major_versions] }
      end
      let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 3) }

      it "keeps the patch for the newer locked version and flags its missing release date" do
        expect(checker.latest_version.to_s).to eq("0.4.3")
        expect(checker.updated_dependencies(requirements_to_unlock: :none))
          .to contain_exactly(having_attributes(previous_version: "0.4.2", version: "0.4.3"))
        expect(Dependabot::UpdateCheckers::CooldownCalculation.cooldown_date_unavailable?(dependency)).to be(true)
      end

      context "when all locked versions have release dates" do
        let(:versions) { %w(0.2.17 0.4.2 0.4.4) }
        let(:resolved) { super().merge("0.4.2" => "0.4.4") }

        it "clears a stale cooldown warning on the aggregate dependency" do
          dependency.metadata[Dependabot::UpdateCheckers::CooldownCalculation::DATE_UNAVAILABLE_METADATA_KEY] = true

          expect(checker.latest_version.to_s).to eq("0.4.4")
          expect(Dependabot::UpdateCheckers::CooldownCalculation.cooldown_date_unavailable?(dependency)).to be(false)
        end
      end
    end
  end

  describe "transitive fallback updates" do
    let(:dependency_name) { "widget" }
    let(:dependency) do
      Dependabot::Cargo::FileParser.new(dependency_files: dependency_files, source: nil)
                                   .parse.find { |entry| entry.name == dependency_name }
    end
    let(:ignored_versions) { ["= 2.1.0"] }
    let(:raise_on_ignored) { true }
    let(:versions) { %w(2.0.119 2.0.120 2.0.121 2.1.0 3.0.9) }
    let(:release_dates) { {} }
    let(:crates_response) do
      releases = versions.map do |version|
        date = release_dates.fetch(version, "2024-01-01T00:00:00Z")
        { num: version, yanked: false, created_at: date }
      end
      { versions: releases }.to_json
    end
    let(:locked_source) { "registry+https://github.com/rust-lang/crates.io-index" }
    let(:git_source) { "git+https://example.com/widget#0123456789abcdef0123456789abcdef01234567" }
    let(:original_lockfile) do
      <<~TOML
        version = 4

        [[package]]
        name = "consumer"
        version = "0.1.0"
        dependencies = ["widget"]

        [[package]]
        name = "widget"
        version = "2.0.119"
        source = "#{locked_source}"
      TOML
    end
    let(:dependency_files) do
      [super().first, Dependabot::DependencyFile.new(name: "Cargo.lock", content: original_lockfile)]
    end
    let(:normal_selections) { { "2.0.119" => "2.1.0" } }
    let(:precise_selections) { [] }
    let(:generation_selection) { nil }
    let(:candidate_failures) { { "2.0.121" => "error: failed to select a version for `widget`." } }

    before do
      allow(Open3).to receive(:capture2e) do |_, command|
        locked_version = command[/widget[:@]([\d.]+)/, 1]
        candidate = command[/--precise ([\d.]+)/, 1]
        precise_selections << candidate if candidate
        if (failure = candidate_failures[candidate])
          [failure, instance_double(Process::Status, success?: false)]
        else
          version = if candidate && command.include?(locked_source) && generation_selection
                      generation_selection
                    else
                      candidate || normal_selections.fetch(locked_version)
                    end
          lockfile = File.read("Cargo.lock")
          File.write("Cargo.lock", lockfile.gsub(locked_version, version))
          ["", instance_double(Process::Status, success?: true)]
        end
      end
    end

    def lockfile_with_second_widget_version(lockfile, source, version: "1.0.0")
      lockfile.sub('dependencies = ["widget"]', 'dependencies = ["widget 2.0.119"]') + <<~TOML

        [[package]]
        name = "other-consumer"
        version = "0.1.0"
        dependencies = ["widget #{version}"]

        [[package]]
        name = "widget"
        version = "#{version}"
        source = "#{source}"
      TOML
    end

    def generate_updated_lockfile_content(updates)
      file_updater = Dependabot::Cargo::FileUpdater.new(
        dependencies: updates, dependency_files: dependency_files, credentials: credentials
      )

      lockfile = file_updater.updated_dependency_files.find { |file| file.name == "Cargo.lock" }
      content = lockfile&.content
      raise "File updater did not return Cargo.lock content" unless content

      content
    end

    def expect_registry_fallback_applied(requirements_to_unlock, expected_probes: %w(2.0.121 2.0.120))
      updates = checker.updated_dependencies(requirements_to_unlock: requirements_to_unlock)

      expect(updates).to contain_exactly(having_attributes(previous_version: "2.0.119", version: "2.0.120"))
      expect(precise_selections).to eq(expected_probes)
      expect(generate_updated_lockfile_content(updates)).to eq(original_lockfile.gsub("2.0.119", "2.0.120"))
    end

    context "when candidates introduce dependency cycles" do
      let(:versions) { super() + ["2.0.122"] }
      let(:candidate_failures) { { "2.0.122" => consumer_cycle, "2.0.121" => indirect_cycle } }
      let(:consumer_cycle) do
        <<~ERROR
          error: cyclic package dependency: package `consumer v0.1.0` depends on itself. Cycle:
          package `consumer v0.1.0`
              ... which satisfies dependency `consumer = "^0.1"` (locked to 0.1.0) of package `widget v2.0.122`
              ... which satisfies dependency `widget = "^2"` of package `consumer v0.1.0`
        ERROR
      end

      let(:indirect_cycle) do
        <<~ERROR
          error: cyclic package dependency: package `aaaa v1.0.0` depends on itself. Cycle:
          package `aaaa v1.0.0`
              ... which satisfies dependency `aaaa = "^1"` of package `bbbb v1.0.0`
              ... which satisfies dependency `bbbb = "^1"` of package `aaaa v1.0.0`
        ERROR
      end

      it "skips both the direct and indirect cycles and writes the next release to the lockfile" do
        expect_registry_fallback_applied(:none, expected_probes: %w(2.0.122 2.0.121 2.0.120))
      end

      context "with a Git package of the same name" do
        let(:original_lockfile) { lockfile_with_second_widget_version(super(), git_source) }

        it "skips the ignored registry release without updating the Git package" do
          expect_registry_fallback_applied(:none, expected_probes: %w(2.0.122 2.0.121 2.0.120))
          expect(Open3).not_to have_received(:capture2e).with(anything, /widget[:@]1\.0\.0\b/)
        end
      end

      context "when the cyclic candidate is the only permitted upgrade" do
        let(:ignored_versions) { super() + ["= 2.0.122", "= 2.0.120"] }

        it "preserves the ignored update outcome" do
          expect { checker.updated_dependencies(requirements_to_unlock: :none) }
            .to raise_error(Dependabot::AllVersionsIgnored)
          expect(precise_selections).to eq(["2.0.121"])
        end
      end

      context "when a package in the cycle was already present in the normal resolution" do
        let(:ignored_versions) { super() + ["= 2.0.122"] }

        before do
          allow(Open3).to receive(:capture2e).with(anything, /widget:2\.0\.119 -vv$/) do
            resolved = original_lockfile.sub("2.0.119", "2.1.0")
            File.write("Cargo.lock", resolved + <<~TOML)

              [[package]]
              name = "bbbb"
              version = "1.0.0"
              source = "#{locked_source}"
            TOML
            ["", instance_double(Process::Status, success?: true)]
          end
        end

        it "skips the candidate that introduces the cycle and writes the next release" do
          expect_registry_fallback_applied(:none)
        end
      end
    end

    context "when a cooldown expires after the latest eligible version was checked" do
      let(:versions) { %w(2.0.119 2.0.120 2.0.121 2.1.0) }
      let(:release_dates) { { "2.0.121" => "2025-01-01T00:00:00Z" } }
      let(:candidate_failures) { {} }
      let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7) }

      it "verifies and pins the same eligible patch even if a newer one just became available" do
        allow(Time).to receive(:now).and_return(Time.utc(2025, 1, 7, 23, 59, 59))
        expect(checker.latest_version.to_s).to eq("2.0.120")

        allow(Time).to receive(:now).and_return(Time.utc(2025, 1, 8))
        expect_registry_fallback_applied(:own, expected_probes: ["2.0.120"])
      end
    end

    context "when the selected release is cooling down" do
      let(:ignored_versions) { [] }
      let(:release_dates) { { "2.1.0" => Time.now.utc.iso8601 } }
      let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7) }

      it "selects and writes the newest resolvable release outside cooldown" do
        expect_registry_fallback_applied(:own)
      end

      context "with a Git package of the same name" do
        let(:original_lockfile) { lockfile_with_second_widget_version(super(), git_source) }

        it "applies cooldown to the registry line" do
          expect_registry_fallback_applied(:own)
        end
      end
    end

    context "when the crate is locked on two version lines" do
      let(:versions) { %w(1.0.0 1.0.1 1.1.0) + super() }
      let(:original_lockfile) { lockfile_with_second_widget_version(super(), locked_source) }
      let(:normal_selections) { super().merge("1.0.0" => "1.1.0") }
      let(:options) do
        { cargo_ignored_versions_by_locked_version: { "1.0.0" => ignored_versions, "2.0.119" => ["= 2.1.0"] } }
      end
      let(:ignored_versions) { ["= 2.0.120"] }

      def expect_both_locked_lines_updated(updates)
        expect(updates).to contain_exactly(
          having_attributes(previous_version: "1.0.0", version: "1.1.0"),
          having_attributes(previous_version: "2.0.119", version: "2.0.120")
        )
        expect(precise_selections).to eq(%w(2.0.121 2.0.120))
        expect(Open3).to have_received(:capture2e).with(anything, /cargo update -p widget:\S+ -vv/).twice

        content = generate_updated_lockfile_content(updates)
        expect(content).to include('dependencies = ["widget 1.1.0"]', 'dependencies = ["widget 2.0.120"]')
        expect(content).not_to include("2.1.0")
        expect(Open3).not_to have_received(:capture2e).with(anything, /widget[:@]1\.0\.0\b.*--precise/)
      end

      it "selects the fallback without probing or pinning the permitted update on the other line" do
        updates = checker.updated_dependencies(requirements_to_unlock: :own)
        expect_both_locked_lines_updated(updates)
      end

      context "when the older major depends on the newer major of the same crate" do
        let(:original_lockfile) do
          <<~TOML
            version = 4

            [[package]]
            name = "consumer"
            version = "0.1.0"
            dependencies = ["widget 1.0.0"]

            [[package]]
            name = "widget"
            version = "1.0.0"
            source = "#{locked_source}"
            dependencies = ["widget 2.0.119"]

            [[package]]
            name = "widget"
            version = "2.0.119"
            source = "#{locked_source}"
          TOML
        end

        it "verifies the fallback through the upgraded compatibility release" do
          updates = checker.updated_dependencies(requirements_to_unlock: :own)
          expect_both_locked_lines_updated(updates)
        end
      end

      context "with the lockfile-only strategy" do
        let(:requirements_update_strategy) { Dependabot::RequirementsUpdateStrategy::LockfileOnly }

        it "reuses preflight resolution and pins only the fallback when writing both updates" do
          checker.latest_version
          expect(checker).not_to be_up_to_date
          expect(checker.can_update?(requirements_to_unlock: :none)).to be(true)
          updates = checker.updated_dependencies(requirements_to_unlock: :none)

          expect_both_locked_lines_updated(updates)
        end
      end
    end

    context "when a security update is allowed to use a patch" do
      let(:ignored_versions) { [] }
      let(:normal_selections) { { "2.0.119" => "2.0.120" } }
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "cargo",
            vulnerable_versions: [Dependabot::Cargo::Requirement.new("= 2.0.119")]
          )
        ]
      end

      it "preserves the security fix without fallback probes" do
        updates = checker.updated_dependencies(requirements_to_unlock: :own)

        expect(updates).to contain_exactly(having_attributes(previous_version: "2.0.119", version: "2.0.120"))
        expect(generate_updated_lockfile_content(updates)).to eq(original_lockfile.sub("2.0.119", "2.0.120"))
        expect(precise_selections).to be_empty
      end
    end

    context "when Cargo does not upgrade the locked version" do
      let(:normal_selections) { { "2.0.119" => "2.0.119" } }

      it "does not probe older releases" do
        expect(checker.updated_dependencies(requirements_to_unlock: :none)).to be_empty
        expect(precise_selections).to be_empty
      end

      it "resolves only once per unlock mode when Cargo reports a missing feature" do
        command = "cargo update -p widget:2.0.119 -vv"
        error = "package `widget` does not have that feature"
        allow(Open3).to receive(:capture2e).with(anything, command)
                                           .and_return([error, instance_double(Process::Status, success?: false)])

        %i(own none).each do |mode|
          expect(checker.can_update?(requirements_to_unlock: mode)).to be(false)
          expect(checker.updated_dependencies(requirements_to_unlock: mode)).to be_empty
        end

        expect(Open3).to have_received(:capture2e).with(anything, command).twice
      end
    end

    context "when another consumer already has the only permitted candidate" do
      let(:versions) { %w(2.0.119 3.0.0 4.0.0) }
      let(:ignored_versions) { ["= 4.0.0"] }
      let(:normal_selections) { { "2.0.119" => "4.0.0", "3.0.0" => "3.0.0" } }
      let(:original_lockfile) { lockfile_with_second_widget_version(super(), locked_source, version: "3.0.0") }

      before do
        allow(Open3).to receive(:capture2e).with(anything, /--precise 3\.0\.0$/) do
          precise_selections << "3.0.0"
          ["", instance_double(Process::Status, success?: true)]
        end
      end

      it "reports an ignored update when the probe leaves both consumers unchanged" do
        expect { checker.updated_dependencies(requirements_to_unlock: :none) }
          .to raise_error(Dependabot::AllVersionsIgnored)
        expect(precise_selections).to eq(["3.0.0"])
      end
    end

    context "when a candidate probe cannot access the registry" do
      let(:candidate_failures) { { "2.0.121" => "error: failed to query registry: got 401" } }

      it "surfaces the registry error without trying the next candidate" do
        expect { checker.updated_dependencies(requirements_to_unlock: :none) }
          .to raise_error(Dependabot::DependencyFileNotResolvable, /got 401/)
        expect(precise_selections).to eq(["2.0.121"])
      end
    end

    context "when lockfile generation cannot reproduce the verified transition" do
      let(:versions) { super() + ["2.0.122"] }
      let(:generation_selection) { "2.1.0" }

      it "stops at the first verified candidate and fails if generation selects the excluded version" do
        updates = checker.updated_dependencies(requirements_to_unlock: :none)

        expect(updates).to contain_exactly(having_attributes(previous_version: "2.0.119", version: "2.0.122"))
        expect(precise_selections).to eq(["2.0.122"])
        expect { generate_updated_lockfile_content(updates) }.to raise_error(
          Dependabot::DependencyFileNotResolvable, "Cargo did not update widget from 2.0.119 to 2.0.122"
        )
      end
    end
  end

  describe "with cooldown options" do
    let(:update_cooldown) do
      Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7)
    end
    let(:expected_cooldown_options) do
      Dependabot::Package::ReleaseCooldownOptions.new(
        default_days: 7,
        semver_major_days: 7,
        semver_minor_days: 7,
        semver_patch_days: 7,
        include: [],
        exclude: []
      )
    end

    before do
      latest_version = instance_double(Dependabot::Cargo::UpdateChecker::LatestVersionFinder)
      allow(latest_version)
        .to receive(:latest_version).and_return(Gem::Version.new("1.5.0"))
      allow(Dependabot::Cargo::UpdateChecker::LatestVersionFinder)
        .to receive(:new).and_return(latest_version)
    end

    it "passes cooldown_options to LatestVersionFinder" do
      checker.latest_version

      expect(Dependabot::Cargo::UpdateChecker::LatestVersionFinder).to have_received(:new).with(
        hash_including(
          cooldown_options: an_object_having_attributes(
            default_days: expected_cooldown_options.default_days,
            semver_major_days: expected_cooldown_options.semver_major_days,
            semver_minor_days: expected_cooldown_options.semver_minor_days,
            semver_patch_days: expected_cooldown_options.semver_patch_days,
            include: expected_cooldown_options.include,
            exclude: expected_cooldown_options.exclude
          )
        )
      )
    end
  end

  # Test cases for version capping fix - prevents VersionResolver from returning
  # versions higher than latest_version
  describe "#fetch_latest_resolvable_version version capping" do
    subject(:fetch_latest_resolvable_version) do
      checker.send(:fetch_latest_resolvable_version, unlock_requirement: true)
    end

    # Use time dependency (which has existing fixtures) but override with our test scenario
    let(:dependency_name) { "time" }
    let(:dependency_version) { "0.0.7" }
    let(:manifest_fixture_name) { "bare_version_specified" }
    let(:lockfile_fixture_name) { "bare_version_specified" }

    # Override the requirements to match our test scenario
    let(:requirements) do
      [{ file: "Cargo.toml", requirement: "0.0.7", groups: [], source: nil }]
    end

    context "when VersionResolver returns a version higher than latest_version" do
      before do
        # Create a mock VersionResolver instance
        version_resolver = instance_double(Dependabot::Cargo::UpdateChecker::VersionResolver)
        allow(version_resolver).to receive(:latest_resolvable_version).and_return(Gem::Version.new("0.1.0"))

        # Mock VersionResolver.new to return our mock
        allow(Dependabot::Cargo::UpdateChecker::VersionResolver)
          .to receive(:new)
          .and_return(version_resolver)

        # Mock latest_version to return 0.0.8
        allow(checker).to receive(:latest_version).and_return(Gem::Version.new("0.0.8"))
      end

      it "caps the result to latest_version" do
        expect(fetch_latest_resolvable_version).to eq(Gem::Version.new("0.0.8"))
      end
    end

    context "when VersionResolver returns a version equal to latest_version" do
      before do
        # Create a mock VersionResolver instance
        version_resolver = instance_double(Dependabot::Cargo::UpdateChecker::VersionResolver)
        allow(version_resolver).to receive(:latest_resolvable_version).and_return(Gem::Version.new("0.0.8"))

        # Mock VersionResolver.new to return our mock
        allow(Dependabot::Cargo::UpdateChecker::VersionResolver)
          .to receive(:new)
          .and_return(version_resolver)

        allow(checker).to receive(:latest_version).and_return(Gem::Version.new("0.0.8"))
      end

      it "returns the resolved version unchanged" do
        expect(fetch_latest_resolvable_version).to eq(Gem::Version.new("0.0.8"))
      end
    end

    context "when VersionResolver returns a version lower than latest_version" do
      before do
        # Create a mock VersionResolver instance
        version_resolver = instance_double(Dependabot::Cargo::UpdateChecker::VersionResolver)
        allow(version_resolver).to receive(:latest_resolvable_version).and_return(Gem::Version.new("0.0.7"))

        # Mock VersionResolver.new to return our mock
        allow(Dependabot::Cargo::UpdateChecker::VersionResolver)
          .to receive(:new)
          .and_return(version_resolver)

        allow(checker).to receive(:latest_version).and_return(Gem::Version.new("0.0.8"))
      end

      it "returns the resolved version unchanged" do
        expect(fetch_latest_resolvable_version).to eq(Gem::Version.new("0.0.7"))
      end
    end

    context "with git dependency (should not apply version capping)" do
      let(:dependency_name) { "utf8-ranges" }
      let(:dependency_version) { "83141b376b93484341c68fbca3ca110ae5cd2708" }
      let(:manifest_fixture_name) { "git_dependency" }
      let(:lockfile_fixture_name) { "git_dependency" }
      let(:requirements) do
        [{
          file: "Cargo.toml",
          requirement: nil,
          groups: ["dependencies"],
          source: {
            type: "git",
            url: "https://github.com/BurntSushi/utf8-ranges",
            branch: nil,
            ref: nil
          }
        }]
      end

      before do
        git_url = "https://github.com/BurntSushi/utf8-ranges.git"
        git_header = {
          "content-type" => "application/x-git-upload-pack-advertisement"
        }
        stub_request(:get, git_url + "/info/refs?service=git-upload-pack")
          .with(basic_auth: %w(x-access-token token))
          .to_return(
            status: 200,
            body: fixture("git", "upload_packs", "utf8-ranges"),
            headers: git_header
          )
      end

      it "does not apply version capping for git dependencies" do
        # Git dependencies should not be subject to version capping
        # since they return SHA hashes, not semantic versions
        expect { fetch_latest_resolvable_version }.not_to raise_error
      end
    end
  end
end
