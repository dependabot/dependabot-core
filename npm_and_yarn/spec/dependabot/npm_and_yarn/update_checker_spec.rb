# typed: false
# frozen_string_literal: true

# Sorbet cannot resolve child-context-only fixtures and dynamically nested error constants.

require "spec_helper"

require "dependabot/dependency_file"
require "dependabot/dependency"
require "dependabot/npm_and_yarn/metadata_finder"
require "dependabot/npm_and_yarn/update_checker"
require "dependabot/requirements_update_strategy"
require_common_spec "update_checkers/shared_examples_for_update_checkers"

RSpec.describe Dependabot::NpmAndYarn::UpdateChecker do
  def build_vulnerability_audit(attributes)
    Dependabot::UpdateCheckers::VulnerabilityAudit.from_object(
      {
        "dependency_name" => dependency.name,
        "fix_available" => false,
        "fix_updates" => [],
        "top_level_ancestors" => []
      }.merge(attributes)
    )
  end

  let(:dependency_version) { "1.0.0" }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: dependency_version,
      requirements: [
        { file: "package.json", requirement: "^1.0.0", groups: [], source: nil }
      ],
      package_manager: "npm_and_yarn"
    )
  end
  let(:target_version) { "1.7.0" }
  let(:unscoped_dependency_name) { dependency_name.split("/").last }
  let(:escaped_dependency_name) { dependency_name.gsub("/", "%2F") }
  let(:dependency_name) { "etag" }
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
  let(:options) { {} }
  let(:dependency_files) { project_dependency_files("npm6/no_lockfile") }
  let(:requirements_update_strategy) { nil }
  let(:security_advisories) { [] }
  let(:ignored_versions) { [] }
  let(:update_cooldown) { nil }
  let(:checker) do
    described_class.new(
      dependency: dependency,
      dependency_files: dependency_files,
      credentials: credentials,
      ignored_versions: ignored_versions,
      security_advisories: security_advisories,
      requirements_update_strategy: requirements_update_strategy,
      update_cooldown: update_cooldown,
      options: options
    )
  end
  let(:registry_response) do
    fixture("npm_responses", "#{escaped_dependency_name}.json")
  end
  let(:registry_listing_url) { "#{registry_base}/#{escaped_dependency_name}" }
  let(:registry_base) { "https://registry.npmjs.org" }

  before do
    stub_request(:get, registry_listing_url)
      .to_return(status: 200, body: registry_response)
    stub_request(:head, "#{registry_base}/#{dependency_name}/-/#{unscoped_dependency_name}-#{target_version}.tgz")
      .to_return(status: 200)
    allow(Dependabot::Experiments).to receive(:enabled?)
      .with(:enable_audit_fix_fallback).and_return(false)
  end

  after do
    Dependabot::Experiments.reset!
  end

  it_behaves_like "an update checker"

  describe "#initialize" do
    it "activates the npm selector for the dependency files" do
      allow(Dependabot::NpmAndYarn::Helpers).to receive(:activate_npm_version_selector)

      checker

      expect(Dependabot::NpmAndYarn::Helpers).to have_received(:activate_npm_version_selector)
        .with(dependency_files)
    end

    it "sets the registry context before activating the npm selector" do
      expect(Dependabot::NpmAndYarn::Helpers).to receive(:dependency_files=).with(dependency_files).ordered
      expect(Dependabot::NpmAndYarn::Helpers).to receive(:credentials=).with(credentials).ordered
      expect(Dependabot::NpmAndYarn::Helpers).to receive(:activate_npm_version_selector)
        .with(dependency_files).ordered

      checker
    end
  end

  describe "#vulnerable?" do
    context "when the dependency has multiple versions" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "foo",
          version: "1.0.0",
          requirements: (foo_v1.requirements + foo_v2.requirements).uniq,
          package_manager: "npm_and_yarn",
          metadata: { all_versions: [foo_v1, foo_v2] }
        )
      end

      let(:foo_v1) do
        Dependabot::Dependency.new(
          name: "foo",
          version: "1.0.0",
          requirements: [{
            file: "package.json",
            requirement: "^1.0.0",
            groups: nil,
            source: nil
          }],
          package_manager: "npm_and_yarn"
        )
      end

      let(:foo_v2) do
        Dependabot::Dependency.new(
          name: "foo",
          version: "2.0.0",
          requirements: [{
            file: "package-lock.json",
            requirement: "^2.0.0",
            groups: ["dependencies"],
            source: { type: "registry", url: "https://registry.npmjs.org" }
          }],
          package_manager: "npm_and_yarn"
        )
      end

      context "when any of the versions is vulnerable" do
        let(:security_advisories) do
          [
            Dependabot::SecurityAdvisory.new(
              dependency_name: "foo",
              package_manager: "npm_and_yarn",
              vulnerable_versions: [">=2.0.0 <2.0.3"],
              safe_versions: [">=1.0.0 <2.0.0", ">=2.0.3"]
            )
          ]
        end

        it "returns true" do
          expect(checker.vulnerable?).to be(true)
        end
      end

      context "when none of the versions is vulnerable" do
        let(:security_advisories) do
          [
            Dependabot::SecurityAdvisory.new(
              dependency_name: "foo",
              package_manager: "npm_and_yarn",
              vulnerable_versions: ["<1.0.0"],
              safe_versions: [">=1.0.0"]
            )
          ]
        end

        it "returns false" do
          expect(checker.vulnerable?).to be(false)
        end
      end
    end
  end

  describe "#up_to_date?" do
    context "with no lockfile" do
      let(:dependency_files) { project_dependency_files("npm8/packages_name_outdated_no_lockfile") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "etag",
          version: nil,
          requirements: [{
            requirement: "^1.0.0",
            file: "package.json",
            groups: [],
            source: nil
          }],
          package_manager: "npm_and_yarn"
        )
      end

      it "returns false when there is a newer version available" do
        expect(checker).not_to be_up_to_date
      end
    end

    context "with a latest version requirement" do
      let(:dependency_files) { project_dependency_files("npm8/latest_requirement") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "etag",
          version: nil,
          requirements: [
            { file: "package.json", requirement: "latest", groups: [], source: nil }
          ],
          package_manager: "npm_and_yarn"
        )
      end

      it "is up to date because there's nothing to update" do
        expect(checker).to be_up_to_date
      end
    end
  end

  describe "#can_update?" do
    subject(:can_update) { checker.can_update?(requirements_to_unlock: :own) }

    context "when the dependency is outdated" do
      it { is_expected.to be_truthy }

      context "with no version" do
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "etag",
            version: nil,
            requirements: [{
              file: "package.json",
              requirement: "^0.9.0",
              groups: [],
              source: nil
            }],
            package_manager: "npm_and_yarn"
          )
        end

        it { is_expected.to be_truthy }
      end
    end

    context "when the dependency is up-to-date" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "etag",
          version: "1.7.0",
          requirements: [{
            file: "package.json",
            requirement: "^1.0.0",
            groups: [],
            source: nil
          }],
          package_manager: "npm_and_yarn"
        )
      end

      it { is_expected.to be_falsey }

      context "with no version" do
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "etag",
            version: nil,
            requirements: [{
              file: "package.json",
              requirement: requirement,
              groups: [],
              source: nil
            }],
            package_manager: "npm_and_yarn"
          )
        end

        context "when a requirement that exactly matches" do
          let(:requirement) { "^1.7.0" }

          it { is_expected.to be_falsey }
        end

        context "when a requirement that covers and doesn't exactly match" do
          let(:requirement) { "^1.6.0" }

          it { is_expected.to be_falsey }
        end
      end

      context "when dealing with a locked transitive security update" do
        let(:dependency_files) { project_dependency_files("npm8/locked_transitive_dependency") }
        let(:dependency_name) { "@dependabot-fixtures/npm-transitive-dependency" }
        let(:security_advisories) do
          [
            Dependabot::SecurityAdvisory.new(
              dependency_name: dependency_name,
              package_manager: "npm_and_yarn",
              vulnerable_versions: ["< 1.0.1"]
            )
          ]
        end
        let(:dependency_version) { "1.0.0" }
        let(:target_version) { "1.0.1" }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: dependency_name,
            version: dependency_version,
            requirements: [],
            package_manager: "npm_and_yarn"
          )
        end

        it "can't update without unlocking" do
          expect(can_update).to be(false)
        end

        it "allows full unlocking" do
          expect(checker.can_update?(requirements_to_unlock: :all)).to be(true)
        end
      end

      context "when a transitive dependency is able to update without unlocking its parent but is still vulnerable" do
        let(:dependency_files) { project_dependency_files("npm8/transitive_dependency_locked_but_updateable") }
        let(:dependency_name) { "@dependabot-fixtures/npm-transitive-dependency-with-more-versions" }

        let(:security_advisories) do
          [
            Dependabot::SecurityAdvisory.new(
              dependency_name: dependency_name,
              package_manager: "npm_and_yarn",
              vulnerable_versions: ["< 2.0.0"]
            )
          ]
        end
        let(:dependency_version) { "1.0.0" }
        let(:target_version) { "2.0.0" }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: dependency_name,
            version: dependency_version,
            requirements: [],
            package_manager: "npm_and_yarn"
          )
        end

        it "can't update without unlocking" do
          expect(can_update).to be(false)
        end

        it "allows full unlocking" do
          expect(checker.can_update?(requirements_to_unlock: :all)).to be(true)
        end
      end
    end

    context "when dealing with a scoped package name" do
      let(:dependency_name) { "@dependabot-fixtures/npm-parent-dependency" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.0.0",
          requirements: [{
            file: "package.json",
            requirement: "^1.0.0",
            groups: [],
            source: nil
          }],
          package_manager: "npm_and_yarn"
        )
      end
      let(:target_version) { "2.0.2" }

      before do
        allow_any_instance_of(described_class::VersionResolver)
          .to receive(:latest_resolvable_version)
          .and_return(Dependabot::NpmAndYarn::Version.new("1.7.0"))
      end

      it { is_expected.to be_truthy }
    end
  end

  describe "#latest_version" do
    subject(:latest_version) { checker.latest_version }

    let(:dependency_files) { project_dependency_files("npm6/no_lockfile") }

    it "delegates to PackageLatestVersionFinder" do
      expect(described_class::PackageLatestVersionFinder).to receive(:new).with(
        dependency: dependency,
        credentials: credentials,
        dependency_files: dependency_files,
        ignored_versions: ignored_versions,
        raise_on_ignored: false,
        security_advisories: security_advisories,
        security_updates_only: false,
        cooldown_options: nil
      ).and_call_original

      expect(checker.latest_version).to eq(Dependabot::NpmAndYarn::Version.new("1.7.0"))
    end

    it "only hits the registry once" do
      checker.latest_version
      expect(WebMock).to have_requested(:get, registry_listing_url).once
    end

    context "with multiple requirements" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "preact",
          version: "0.1.0",
          package_manager: "npm_and_yarn",
          requirements: [
            {
              requirement: "^0.1.0",
              file: "package-lock.json",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            },
            {
              requirement: "^0.1.0",
              file: "yarn.lock",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.yarnpkg.com" }
            }
          ]
        )
      end

      before do
        stub_request(:get, "https://registry.npmjs.org/preact")
          .and_return(status: 200, body: JSON.pretty_generate({}))
      end

      specify { expect { latest_version }.not_to raise_error }
    end

    context "with a git dependency" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "is-number",
          version: current_version,
          requirements: [{
            requirement: req,
            file: "package.json",
            groups: ["devDependencies"],
            source: {
              type: "git",
              url: "https://github.com/jonschlinkert/is-number",
              branch: nil,
              ref: ref
            }
          }],
          package_manager: "npm_and_yarn"
        )
      end
      let(:upload_pack_fixture) { "is-number" }
      let(:commit_compare_response) do
        fixture("github", "commit_compare_diverged.json")
      end
      let(:registry_listing_url) { "https://registry.npmjs.org/is-number" }
      let(:registry_response) do
        fixture("npm_responses", "is_number.json")
      end
      let(:current_version) { "d5ac0584ee9ae7bd9288220a39780f155b9ad4c8" }

      before do
        git_url = "https://github.com/jonschlinkert/is-number.git"
        git_header = {
          "content-type" => "application/x-git-upload-pack-advertisement"
        }
        stub_request(:get, git_url + "/info/refs?service=git-upload-pack")
          .with(basic_auth: %w(x-access-token token))
          .to_return(
            status: 200,
            body: fixture("git", "upload_packs", upload_pack_fixture),
            headers: git_header
          )
        stub_request(:get, registry_listing_url + "/4.0.0")
          .to_return(status: 200)

        repo_url = "https://api.github.com/repos/jonschlinkert/is-number"
        stub_request(:get, repo_url + "/compare/4.0.0...#{ref}")
          .to_return(
            status: 200,
            body: commit_compare_response,
            headers: { "Content-Type" => "application/json" }
          )
      end

      context "with a branch" do
        let(:ref) { "master" }
        let(:req) { nil }

        it "fetches the latest SHA-1 hash of the head of the branch" do
          expect(checker.latest_version)
            .to eq("0c6b15a88bc10cd47f67a09506399dfc9ddc075d")
        end

        context "when ref doesn't exist" do
          let(:ref) { "nonexistent" }
          let(:req) { nil }

          it "fetches the latest SHA-1 hash of the head of the branch" do
            expect(checker.latest_version).to eq(current_version)
          end
        end

        context "when dealing with a dependency that doesn't have a release" do
          before do
            stub_request(:get, registry_listing_url)
              .to_return(status: 404, body: "{}")
          end

          it "fetches the latest SHA-1 hash of the head of the branch" do
            expect(checker.latest_version)
              .to eq("0c6b15a88bc10cd47f67a09506399dfc9ddc075d")
          end
        end

        context "when a dependency returns 405 status" do
          before do
            stub_request(:get, registry_listing_url)
              .to_return(status: 405, body: "{}")
          end

          it "fetches the latest SHA-1 hash of the head of the branch" do
            expect(checker.latest_version)
              .to eq("0c6b15a88bc10cd47f67a09506399dfc9ddc075d")
          end
        end
      end

      context "with a commit ref" do
        let(:ref) { "d5ac058" }
        let(:req) { nil }

        it "returns the current version" do
          expect(checker.latest_version).to eq(current_version)
        end
      end

      context "with a ref that looks like a version" do
        let(:ref) { "2.0.0" }
        let(:req) { nil }

        it "fetches the latest SHA-1 hash of the latest version tag" do
          expect(checker.latest_version)
            .to eq("0c6b15a88bc10cd47f67a09506399dfc9ddc075d")
        end

        context "when there are no tags" do
          let(:upload_pack_fixture) { "no_tags" }

          it { is_expected.to be_nil }
        end

        context "with a cooldown period configured" do
          let(:update_cooldown) do
            Dependabot::Package::ReleaseCooldownOptions.new(default_days: 90)
          end

          before do
            allow(checker.send(:git_commit_checker))
              .to receive(:refs_for_tag_with_detail)
              .and_return(
                [
                  Dependabot::GitTagWithDetail.new(tag: "3.0.0", release_date: "2018-01-02"),
                  Dependabot::GitTagWithDetail.new(
                    tag: "4.0.0",
                    release_date: Time.now.strftime("%Y-%m-%d")
                  )
                ]
              )
          end

          it "skips the version tag still within its cooldown window" do
            expect(checker.latest_version)
              .to eq("af885e2e890b9ef0875edd2b117305119ee5bdc5")
          end

          context "when there is no cooldown (e.g. a security update)" do
            let(:update_cooldown) { nil }

            it "uses the latest version tag" do
              expect(checker.latest_version)
                .to eq("0c6b15a88bc10cd47f67a09506399dfc9ddc075d")
            end
          end
        end
      end

      context "with a requirement" do
        let(:ref) { "master" }
        let(:req) { "^2.0.0" }
        let(:current_version) { "2.0.2" }

        it "fetches the latest version tag" do
          expect(checker.latest_version).to eq(Dependabot::NpmAndYarn::Version.new("4.0.0"))
        end

        context "when there are no tags" do
          let(:upload_pack_fixture) { "no_tags" }

          it { is_expected.to be_nil }
        end
      end
    end
  end

  describe "#lowest_security_fix_version" do
    subject(:lowest_security_fix) { checker.lowest_security_fix_version }

    let(:target_version) { "1.0.1" }

    it "finds the lowest available non-vulnerable version" do
      expect(checker.lowest_security_fix_version)
        .to eq(Dependabot::NpmAndYarn::Version.new("1.0.1"))
    end

    context "with a security vulnerability" do
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "npm_and_yarn",
            vulnerable_versions: ["<= 1.2.0"]
          )
        ]
      end

      let(:target_version) { "1.2.1" }

      it "finds the lowest available non-vulnerable version" do
        expect(lowest_security_fix).to eq(Dependabot::NpmAndYarn::Version.new("1.2.1"))
      end
    end

    context "when the VulnerabilityAudit finds multiple top-level ancestors" do
      let(:vulnerability_auditor) do
        instance_double(described_class::VulnerabilityAuditor)
      end

      before do
        allow(described_class::VulnerabilityAuditor).to receive(:new).and_return(vulnerability_auditor)
        allow(vulnerability_auditor).to receive(:audit).and_return(
          build_vulnerability_audit(
            "fix_available" => true,
            "top_level_ancestors" => %w(applause lodash)
          )
        )
      end

      it "returns nil to force a full unlock" do
        expect(lowest_security_fix).to be_nil
      end
    end
  end

  describe "#latest_resolvable_version" do
    subject { checker.latest_resolvable_version }

    it { is_expected.to eq(Dependabot::NpmAndYarn::Version.new("1.7.0")) }

    context "when dealing with a sub-dependency" do
      let(:dependency_name) { "@dependabot-fixtures/npm-transitive-dependency" }
      let(:target_version) { "1.0.1" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.0.0",
          requirements: [],
          package_manager: "npm_and_yarn"
        )
      end

      it "delegates to SubdependencyVersionResolver" do
        dummy_version_resolver =
          instance_double(described_class::SubdependencyVersionResolver)

        expect(described_class::SubdependencyVersionResolver)
          .to receive(:new)
          .with(
            dependency: dependency,
            credentials: credentials,
            dependency_files: dependency_files,
            ignored_versions: ignored_versions,
            latest_allowable_version: Dependabot::NpmAndYarn::Version.new("1.0.1"),
            repo_contents_path: nil,
            security_advisories: security_advisories
          ).and_return(dummy_version_resolver)
        expect(dummy_version_resolver)
          .to receive(:latest_resolvable_version)
          .and_return(Dependabot::NpmAndYarn::Version.new("1.0.0"))

        expect(checker.latest_resolvable_version)
          .to eq(Dependabot::NpmAndYarn::Version.new("1.0.0"))
      end
    end
  end

  describe "#preferred_resolvable_version" do
    subject { checker.preferred_resolvable_version }

    it { is_expected.to eq(Dependabot::NpmAndYarn::Version.new("1.7.0")) }

    context "with a security vulnerability" do
      let(:dependency_version) { "1.1.0" }
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: "rails",
            package_manager: "npm_and_yarn",
            vulnerable_versions: ["~1.1.0", "1.2.0", "1.3.0"]
          )
        ]
      end
      let(:target_version) { "1.2.1" }

      it { is_expected.to eq(Dependabot::NpmAndYarn::Version.new("1.2.1")) }

      context "when dealing with a sub-dependency" do
        let(:dependency_name) { "@dependabot-fixtures/npm-transitive-dependency" }
        let(:target_version) { "1.0.1" }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: dependency_name,
            version: "1.0.0",
            requirements: [],
            package_manager: "npm_and_yarn"
          )
        end
        let(:security_advisories) do
          [
            Dependabot::SecurityAdvisory.new(
              dependency_name: "rails",
              package_manager: "npm_and_yarn",
              vulnerable_versions: ["<= 1.0.0"]
            )
          ]
        end

        it "delegates to SubdependencyVersionResolver" do
          dummy_version_resolver =
            instance_double(described_class::SubdependencyVersionResolver)

          expect(described_class::SubdependencyVersionResolver)
            .to receive(:new)
            .with(
              dependency: dependency,
              credentials: credentials,
              dependency_files: dependency_files,
              ignored_versions: ignored_versions,
              latest_allowable_version: Dependabot::NpmAndYarn::Version.new("1.0.1"),
              repo_contents_path: nil,
              security_advisories: security_advisories
            ).and_return(dummy_version_resolver)
          expect(dummy_version_resolver)
            .to receive(:latest_resolvable_version)
            .and_return(Dependabot::NpmAndYarn::Version.new("1.0.1"))

          expect(checker.preferred_resolvable_version)
            .to eq(Dependabot::NpmAndYarn::Version.new("1.0.1"))
        end
      end
    end
  end

  describe "#lowest_resolvable_security_fix_version" do
    subject(:lowest_resolvable_security_fix_version) { checker.lowest_resolvable_security_fix_version }

    let(:dependency_files) { project_dependency_files("npm8/locked_transitive_dependency") }
    let(:dependency_name) { "@dependabot-fixtures/npm-transitive-dependency" }
    let(:target_version) { "1.2.1" }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: dependency_name,
        version: "1.0.0",
        requirements: [],
        package_manager: "npm_and_yarn"
      )
    end

    context "when the dependency is not vulnerable" do
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "npm_and_yarn",
            vulnerable_versions: ["<1.0.0"],
            safe_versions: [">=1.0.0 <2.0.0"]
          )
        ]
      end

      it "raises an error" do
        expect { lowest_resolvable_security_fix_version }.to raise_error("Dependency not vulnerable!")
      end
    end

    context "when the dependency is vulnerable" do
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "npm_and_yarn",
            vulnerable_versions: ["<1.2.1"],
            safe_versions: [">=1.2.1 <2.0.0"]
          )
        ]
      end

      context "when the dependency is top-level" do
        let(:dependency_name) { "@dependabot-fixtures/npm-parent-dependency" }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: dependency_name,
            version: "1.0.0",
            requirements: [{
              file: "package.json",
              requirement: "^1.0.0",
              groups: [],
              source: nil
            }],
            package_manager: "npm_and_yarn"
          )
        end
        let(:target_version) { "2.0.2" }

        it "returns the lowest security fix version" do
          allow(checker).to receive(:lowest_security_fix_version).and_return(
            Dependabot::NpmAndYarn::Version.new(target_version)
          )
          expect(lowest_resolvable_security_fix_version).to eq(Dependabot::NpmAndYarn::Version.new(target_version))
        end
      end

      context "when the dependency is not top-level" do
        before { allow(dependency).to receive(:top_level?).and_return(false) }

        context "when there are conflicting dependencies" do
          before { allow(checker).to receive(:conflicting_dependencies).and_return(["conflict"]) }

          it { is_expected.to be_nil }
        end

        context "when there are no conflicting dependencies" do
          before { allow(checker).to receive(:conflicting_dependencies).and_return([]) }

          it "returns the latest resolvable transitive security fix version with no unlock" do
            allow(checker)
              .to receive(:latest_resolvable_transitive_security_fix_version_with_no_unlock)
              .and_return(Dependabot::NpmAndYarn::Version.new(target_version))
            expect(lowest_resolvable_security_fix_version).to eq(Dependabot::NpmAndYarn::Version.new(target_version))
          end
        end
      end
    end
  end

  describe "#latest_resolvable_version_with_no_unlock" do
    subject { checker.latest_resolvable_version_with_no_unlock }

    context "with a non-git dependency" do
      let(:dependency_files) { project_dependency_files("npm6/no_lockfile") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "etag",
          version: "1.0.0",
          requirements: requirements,
          package_manager: "npm_and_yarn"
        )
      end
      let(:requirements) do
        [{
          file: "package.json",
          requirement: req_string,
          groups: [],
          source: nil
        }]
      end
      let(:req_string) { "^1.0.0" }

      it "delegates to PackageLatestVersionFinder" do
        expect(described_class::PackageLatestVersionFinder).to receive(:new).with(
          dependency: dependency,
          credentials: credentials,
          dependency_files: dependency_files,
          ignored_versions: ignored_versions,
          raise_on_ignored: false,
          security_advisories: security_advisories,
          security_updates_only: false,
          cooldown_options: nil
        ).and_call_original

        expect(checker.latest_resolvable_version_with_no_unlock)
          .to eq(Dependabot::NpmAndYarn::Version.new("1.7.0"))
      end
    end

    context "when dealing with a sub-dependency" do
      let(:dependency_name) { "@dependabot-fixtures/npm-transitive-dependency" }
      let(:target_version) { "1.0.1" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.0.0",
          requirements: [],
          package_manager: "npm_and_yarn"
        )
      end

      it "delegates to SubdependencyVersionResolver" do
        dummy_version_resolver =
          instance_double(described_class::SubdependencyVersionResolver)

        expect(described_class::SubdependencyVersionResolver)
          .to receive(:new)
          .with(
            dependency: dependency,
            credentials: credentials,
            dependency_files: dependency_files,
            ignored_versions: ignored_versions,
            latest_allowable_version: Dependabot::NpmAndYarn::Version.new("1.0.1"),
            repo_contents_path: nil,
            security_advisories: security_advisories
          ).and_return(dummy_version_resolver)
        expect(dummy_version_resolver)
          .to receive(:latest_resolvable_version)
          .and_return(Dependabot::NpmAndYarn::Version.new("1.0.0"))

        expect(checker.latest_resolvable_version_with_no_unlock)
          .to eq(Dependabot::NpmAndYarn::Version.new("1.0.0"))
      end
    end

    context "with a git dependency" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "is-number",
          version: current_version,
          requirements: [{
            requirement: req,
            file: "package.json",
            groups: ["devDependencies"],
            source: {
              type: "git",
              url: "https://github.com/jonschlinkert/is-number",
              branch: nil,
              ref: ref
            }
          }],
          package_manager: "npm_and_yarn"
        )
      end
      let(:current_version) { "d5ac0584ee9ae7bd9288220a39780f155b9ad4c8" }

      before do
        git_url = "https://github.com/jonschlinkert/is-number.git"
        git_header = {
          "content-type" => "application/x-git-upload-pack-advertisement"
        }
        stub_request(:get, git_url + "/info/refs?service=git-upload-pack")
          .with(basic_auth: %w(x-access-token token))
          .to_return(
            status: 200,
            body: fixture("git", "upload_packs", "is-number"),
            headers: git_header
          )
      end

      context "with a branch" do
        let(:ref) { "master" }
        let(:req) { nil }

        it "fetches the latest SHA-1 hash of the head of the branch" do
          expect(checker.latest_resolvable_version_with_no_unlock)
            .to eq("0c6b15a88bc10cd47f67a09506399dfc9ddc075d")
        end
      end

      context "with a ref that looks like a version" do
        let(:ref) { "2.0.0" }
        let(:req) { nil }

        it "fetches the latest SHA-1 hash of the latest version tag" do
          expect(checker.latest_resolvable_version_with_no_unlock)
            .to eq(current_version)
        end
      end

      context "with a requirement" do
        let(:ref) { "master" }
        let(:req) { "^2.0.0" }

        it "fetches the latest SHA-1 hash of the latest version tag" do
          expect(checker.latest_resolvable_version_with_no_unlock)
            .to eq(current_version)
        end

        context "when dealing with a numeric version" do
          let(:current_version) { "2.0.2" }

          it "return a numeric version" do
            expect(checker.latest_resolvable_version_with_no_unlock)
              .to eq(Dependabot::NpmAndYarn::Version.new("2.0.2"))
          end
        end
      end
    end
  end

  describe "#latest_resolvable_previous_version" do
    subject(:latest_resolvable_previous_version) do
      checker.latest_resolvable_previous_version(updated_version)
    end

    let(:dependency_files) { project_dependency_files("npm6/no_lockfile") }
    let(:updated_version) { Dependabot::NpmAndYarn::Version.new("1.7.0") }

    it "delegates to VersionResolver" do
      dummy_version_resolver = instance_double(described_class::VersionResolver)

      expect(described_class::VersionResolver)
        .to receive(:new)
        .with(
          dependency: dependency,
          credentials: credentials,
          dependency_files: dependency_files,
          latest_version_finder: described_class::PackageLatestVersionFinder,
          latest_allowable_version: updated_version,
          repo_contents_path: nil,
          dependency_group: nil,
          raise_on_ignored: false,
          security_updates_only: false,
          update_cooldown: nil
        ).and_return(dummy_version_resolver)
      expect(dummy_version_resolver)
        .to receive(:latest_resolvable_previous_version)
        .with(updated_version)
        .and_return(Dependabot::NpmAndYarn::Version.new("1.6.0"))

      expect(latest_resolvable_previous_version)
        .to eq(Dependabot::NpmAndYarn::Version.new("1.6.0"))
    end
  end

  describe "#updated_requirements" do
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "etag",
        version: dependency_version,
        requirements: dependency_requirements,
        package_manager: "npm_and_yarn"
      )
    end
    let(:dependency_requirements) do
      [{
        file: "package.json",
        requirement: "^1.0.0",
        groups: [],
        source: nil
      }]
    end

    it "delegates to the RequirementsUpdater" do
      expect(described_class::RequirementsUpdater)
        .to receive(:new)
        .with(
          requirements: dependency_requirements,
          updated_source: nil,
          latest_resolvable_version: "1.7.0",
          update_strategy: Dependabot::RequirementsUpdateStrategy::BumpVersions
        )
        .and_call_original
      expect(checker.updated_requirements)
        .to eq(
          [{
            file: "package.json",
            requirement: "^1.7.0",
            groups: [],
            source: nil
          }]
        )
    end

    context "with a security vulnerability" do
      let(:dependency_version) { "1.1.0" }
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: "rails",
            package_manager: "npm_and_yarn",
            vulnerable_versions: ["~1.1.0", "1.2.0", "1.3.0"]
          )
        ]
      end
      let(:target_version) { "1.2.1" }

      it "delegates to the RequirementsUpdater" do
        expect(described_class::RequirementsUpdater)
          .to receive(:new)
          .with(
            requirements: dependency_requirements,
            updated_source: nil,
            latest_resolvable_version: "1.2.1",
            update_strategy: Dependabot::RequirementsUpdateStrategy::BumpVersions
          )
          .and_call_original
        expect(checker.updated_requirements)
          .to eq(
            [{
              file: "package.json",
              requirement: "^1.2.1",
              groups: [],
              source: nil
            }]
          )
      end
    end

    context "when a requirements_update_strategy has been specified" do
      let(:checker) do
        described_class.new(
          dependency: dependency,
          dependency_files: dependency_files,
          credentials: credentials,
          ignored_versions: ignored_versions,
          security_advisories: security_advisories,
          requirements_update_strategy: Dependabot::RequirementsUpdateStrategy::BumpVersionsIfNecessary
        )
      end

      it "uses the specified requirements_update_strategy" do
        expect(described_class::RequirementsUpdater)
          .to receive(:new)
          .with(
            requirements: dependency_requirements,
            updated_source: nil,
            latest_resolvable_version: "1.7.0",
            update_strategy: Dependabot::RequirementsUpdateStrategy::BumpVersionsIfNecessary
          )
          .and_call_original
        expect(checker.updated_requirements)
          .to eq(
            [{
              file: "package.json",
              requirement: "^1.0.0",
              groups: [],
              source: nil
            }]
          )
      end
    end

    context "when bumping versions with a minor floor" do
      let(:requirements_update_strategy) { Dependabot::RequirementsUpdateStrategy::BumpVersionsMinorFloor }
      let(:target_version) { "1.2.1" }
      let(:updated_requirement) { checker.updated_requirements.first.fetch(:requirement) }

      before do
        allow(checker).to receive(:latest_resolvable_version)
          .and_return(Dependabot::NpmAndYarn::Version.new(target_version))
      end

      it "leaves the patch to the lockfile" do
        expect(updated_requirement).to eq("^1.2.0")
      end

      context "without a lockfile" do
        let(:dependency_version) { nil }

        it "raises the floor to the new version" do
          expect(updated_requirement).to eq("^1.2.1")
        end
      end

      context "with a security vulnerability" do
        let(:dependency_version) { "1.1.0" }
        let(:security_advisories) do
          [
            Dependabot::SecurityAdvisory.new(
              dependency_name: "etag",
              package_manager: "npm_and_yarn",
              vulnerable_versions: ["~1.1.0", "1.2.0", "1.3.0"]
            )
          ]
        end

        it "raises the floor to the fixed version" do
          expect(updated_requirement).to eq("^1.2.1")
        end
      end
    end

    context "with a library (that has a lockfile)" do
      # We've already stubbed hitting the registry for etag (since it's also
      # the dependency we're checking in this spec)
      let(:dependency_files) { project_dependency_files("npm6/etag_no_lockfile") }

      it "delegates to the RequirementsUpdater" do
        expect(described_class::RequirementsUpdater)
          .to receive(:new)
          .with(
            requirements: dependency_requirements,
            updated_source: nil,
            latest_resolvable_version: "1.7.0",
            update_strategy: Dependabot::RequirementsUpdateStrategy::WidenRanges
          )
          .and_call_original
        expect(checker.updated_requirements)
          .to eq(
            [{
              file: "package.json",
              requirement: "^1.0.0",
              groups: [],
              source: nil
            }]
          )
      end
    end

    context "with a git dependency" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "is-number",
          version: dependency_version,
          requirements: dependency_requirements,
          package_manager: "npm_and_yarn"
        )
      end
      let(:dependency_version) { "d5ac0584ee9ae7bd9288220a39780f155b9ad4c8" }
      let(:dependency_requirements) do
        [{
          requirement: "^2.0.0",
          file: "package.json",
          groups: ["devDependencies"],
          source: {
            type: "git",
            url: "https://github.com/jonschlinkert/is-number",
            branch: nil,
            ref: "master"
          }
        }]
      end
      let(:registry_listing_url) { "https://registry.npmjs.org/is-number" }
      let(:registry_response) do
        fixture("npm_responses", "is_number.json")
      end
      let(:commit_compare_response) do
        fixture("github", "commit_compare_diverged.json")
      end

      before do
        git_url = "https://github.com/jonschlinkert/is-number.git"
        git_header = {
          "content-type" => "application/x-git-upload-pack-advertisement"
        }
        stub_request(:get, git_url + "/info/refs?service=git-upload-pack")
          .with(basic_auth: %w(x-access-token token))
          .to_return(
            status: 200,
            body: fixture("git", "upload_packs", "is-number"),
            headers: git_header
          )
        repo_url = "https://api.github.com/repos/jonschlinkert/is-number"
        stub_request(:get, repo_url + "/compare/4.0.0...master")
          .to_return(
            status: 200,
            body: commit_compare_response,
            headers: { "Content-Type" => "application/json" }
          )
        stub_request(:get, registry_listing_url + "/4.0.0")
          .to_return(status: 200)
      end

      it "delegates to the RequirementsUpdater" do
        expect(described_class::RequirementsUpdater)
          .to receive(:new)
          .with(
            requirements: dependency_requirements,
            updated_source: {
              type: "git",
              url: "https://github.com/jonschlinkert/is-number",
              branch: nil,
              ref: "master"
            },
            latest_resolvable_version: "4.0.0",
            update_strategy: Dependabot::RequirementsUpdateStrategy::BumpVersions
          )
          .and_call_original
        expect(checker.updated_requirements)
          .to eq(
            [{
              file: "package.json",
              requirement: "^4.0.0",
              groups: ["devDependencies"],
              source: {
                type: "git",
                url: "https://github.com/jonschlinkert/is-number",
                branch: nil,
                ref: "master"
              }
            }]
          )
      end

      context "with a version that looks like a number" do
        let(:dependency_version) { "0.0.0" }

        it "delegates to the RequirementsUpdater" do
          expect(described_class::RequirementsUpdater)
            .to receive(:new)
            .with(
              requirements: dependency_requirements,
              updated_source: {
                type: "git",
                url: "https://github.com/jonschlinkert/is-number",
                branch: nil,
                ref: "master"
              },
              latest_resolvable_version: "4.0.0",
              update_strategy: Dependabot::RequirementsUpdateStrategy::BumpVersions
            )
            .and_call_original
          expect(checker.updated_requirements)
            .to eq(
              [{
                file: "package.json",
                requirement: "^4.0.0",
                groups: ["devDependencies"],
                source: {
                  type: "git",
                  url: "https://github.com/jonschlinkert/is-number",
                  branch: nil,
                  ref: "master"
                }
              }]
            )
        end
      end
    end

    context "when updating a deprecated dependency with a peer requirement" do
      let(:dependency_files) { project_dependency_files("npm6/peer_dependency_no_lockfile") }
      let(:dependency_name) { "react-dom" }
      let(:registry_response) do
        fixture("npm_responses", "peer_dependency_deprecated.json")
      end
      let(:dependency_requirements) do
        [{
          file: "package.json",
          requirement: "^15.2.0",
          groups: ["dependencies"],
          source: nil
        }]
      end
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "react-dom",
          version: "15.2.0",
          package_manager: "npm_and_yarn",
          requirements: dependency_requirements
        )
      end

      let(:target_version) { "16.3.1" }

      before do
        stub_request(:get, "https://registry.npmjs.org/test")
          .to_return(status: 200)
      end

      it "delegates to the RequirementsUpdater" do
        expect(described_class::RequirementsUpdater)
          .to receive(:new)
          .with(
            requirements: dependency_requirements,
            updated_source: nil,
            latest_resolvable_version: "16.3.1",
            update_strategy: Dependabot::RequirementsUpdateStrategy::WidenRanges
          )
          .and_call_original

        # With npm 10.9.3's improved peer dependency resolution,
        # deprecated dependencies can now be successfully resolved
        expect(checker.updated_requirements)
          .to eq(
            [{
              file: "package.json",
              requirement: "^16.3.1",
              groups: ["dependencies"],
              source: nil
            }]
          )
      end
    end

    context "with multiple requirements" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "@org/etag",
          version: "1.0",
          requirements: [
            {
              file: "package.json",
              requirement: "^1.0",
              groups: [],
              source: {
                type: "registry",
                url: "https://registry.npmjs.org"
              }
            },
            {
              file: "package.json",
              requirement: "^1.0",
              groups: [],
              source: {
                type: "registry",
                url: "https://npm.fury.io/dependabot"
              }
            }
          ],
          package_manager: "npm_and_yarn"
        )
      end

      before do
        stub_request(:get, "https://npm.fury.io/dependabot/@org%2Fetag")
          .and_return(status: 200, body: JSON.pretty_generate({}))
      end

      it "prefers to private registry source" do
        expect(checker.updated_requirements.first).to eq(
          {
            file: "package.json",
            groups: [],
            requirement: "^1.0",
            source: {
              type: "registry",
              url: "https://npm.fury.io/dependabot"
            }
          }
        )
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

  describe "#updated_dependencies_after_full_unlock" do
    let(:dependency_files) { project_dependency_files("npm6/no_lockfile") }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "etag",
        version: dependency_version,
        requirements: dependency_requirements,
        package_manager: "npm_and_yarn"
      )
    end
    let(:dependency_requirements) do
      [{
        file: "package.json",
        requirement: "^1.0.0",
        groups: [],
        source: nil
      }]
    end

    it "delegates to the VersionResolver" do
      dummy_version_resolver = instance_double(described_class::VersionResolver)

      expect(described_class::VersionResolver)
        .to receive(:new)
        .with(
          dependency: dependency,
          credentials: credentials,
          dependency_files: dependency_files,
          latest_version_finder: described_class::PackageLatestVersionFinder,
          latest_allowable_version: Dependabot::NpmAndYarn::Version.new("1.7.0"),
          repo_contents_path: nil,
          dependency_group: nil,
          raise_on_ignored: false,
          security_updates_only: false,
          update_cooldown: nil
        ).and_return(dummy_version_resolver)
      expect(dummy_version_resolver)
        .to receive(:dependency_updates_from_full_unlock)
        .and_return(
          [{
            dependency: Dependabot::Dependency.new(
              name: "etag",
              version: nil,
              package_manager: "npm_and_yarn",
              requirements: [{
                file: "package.json",
                requirement: "^1.6.0",
                groups: ["dependencies"],
                source: nil
              }]
            ),
            version: Dependabot::NpmAndYarn::Version.new("1.7.0"),
            previous_version: nil
          }]
        )

      expect(checker.send(:updated_dependencies_after_full_unlock).first)
        .to eq(
          Dependabot::Dependency.new(
            name: "etag",
            version: "1.7.0",
            package_manager: "npm_and_yarn",
            previous_version: nil,
            requirements: [{
              file: "package.json",
              requirement: "^1.7.0",
              groups: ["dependencies"],
              source: nil
            }],
            previous_requirements: [{
              file: "package.json",
              requirement: "^1.6.0",
              groups: ["dependencies"],
              source: nil
            }]
          )
        )
    end

    # Dependency doesn't consider metadata as part of equality checks
    # so this allows us to check that the metadata is updated in tests.
    RSpec::Matchers.define :including_metadata do |expected|
      match do |actual|
        actual == expected && actual.metadata == expected.metadata
      end
    end

    def contain_exactly_including_metadata(*expected)
      match_array(expected.map { |e| including_metadata(e) })
    end

    def eq_including_metadata(expected_array)
      eq(expected_array).and contain_exactly_including_metadata(*expected_array)
    end

    context "when a top-level dependency and a transitive dependency both need updating" do
      let(:dependency_files) { project_dependency_files("npm8/top_level_and_transitive") }
      let(:registry_listing_url) { "https://registry.npmjs.org/top-level-and-transitive" }
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: "lodash",
            package_manager: "npm_and_yarn",
            vulnerable_versions: ["< 4.17.21"]
          )
        ]
      end
      let(:dependency_version) { "3.10.0" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "lodash",
          version: dependency_version,
          requirements: [{
            file: "package.json",
            requirement: "^3.10.0",
            groups: ["dependencies"],
            source: {
              type: "registry",
              url: "https://registry.npmjs.org"
            }
          }],
          package_manager: "npm_and_yarn"
        )
      end

      before do
        stub_request(:get, "https://registry.npmjs.org/lodash")
          .and_return(status: 200, body: fixture("npm_responses", "lodash.json"))
        stub_request(:head, "https://registry.npmjs.org/lodash/-/lodash-4.17.21.tgz")
          .and_return(status: 200)
      end

      it "correctly selects both top-level and parent of transitive" do
        updated_dependencies = checker.send(:updated_dependencies_after_full_unlock)
        expect(updated_dependencies.count).to eq(2)
        expect(updated_dependencies.first.name).to eq("lodash")
        # The version check uses >= because the native npm helper (vulnerability-auditor.js)
        # resolves versions from the live npm registry, which cannot be mocked from Ruby.
        # This ensures the test passes as long as a non-vulnerable version is selected.
        expect(Gem::Version.new(updated_dependencies.first.version))
          .to be >= Gem::Version.new("4.17.21")
        expect(updated_dependencies.last.name).to eq("applause")
        expect(updated_dependencies.last.version).to eq("2.0.4")
      end
    end

    context "when dealing with a security update for a locked transitive dependency" do
      let(:dependency_files) { project_dependency_files("npm8/locked_transitive_dependency") }
      let(:registry_listing_url) { "https://registry.npmjs.org/locked-transitive-dependency" }
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: "@dependabot-fixtures/npm-transitive-dependency",
            package_manager: "npm_and_yarn",
            vulnerable_versions: ["< 1.0.1"]
          )
        ]
      end
      let(:dependency_version) { "1.0.0" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "@dependabot-fixtures/npm-transitive-dependency",
          version: dependency_version,
          requirements: [],
          package_manager: "npm_and_yarn"
        )
      end

      it "correctly updates the transitive dependency" do
        expect(checker.send(:updated_dependencies_after_full_unlock))
          .to eq_including_metadata(
            [
              Dependabot::Dependency.new(
                name: "@dependabot-fixtures/npm-transitive-dependency",
                version: "1.0.1",
                package_manager: "npm_and_yarn",
                previous_version: "1.0.0",
                requirements: [],
                previous_requirements: [],
                metadata: { information_only: true }
              ),
              Dependabot::Dependency.new(
                name: "@dependabot-fixtures/npm-parent-dependency",
                version: "2.0.2",
                package_manager: "npm_and_yarn",
                previous_version: "2.0.0",
                requirements: [{
                  file: "package.json",
                  requirement: "2.0.2",
                  groups: ["dependencies"],
                  source: {
                    type: "registry",
                    url: "https://registry.npmjs.org"
                  }
                }],
                previous_requirements: [{
                  file: "package.json",
                  requirement: "2.0.0",
                  groups: ["dependencies"],
                  source: {
                    type: "registry",
                    url: "https://registry.npmjs.org"
                  }
                }]
              )
            ]
          )
      end

      context "when a transitive dependency is locked by an intermediate transitive dependency" do
        let(:dependency_files) { project_dependency_files("npm8/transitive_dependency_locked_by_intermediate") }
        let(:registry_listing_url) { "https://registry.npmjs.org/transitive-dependency-locked-by-intermediate" }

        it "correctly updates the transitive dependency" do
          expect(checker.send(:updated_dependencies_after_full_unlock)).to eq_including_metadata(
            [
              Dependabot::Dependency.new(
                name: "@dependabot-fixtures/npm-transitive-dependency",
                package_manager: "npm_and_yarn",
                previous_requirements: [],
                previous_version: "1.0.0",
                requirements: [],
                version: "1.0.1",
                metadata: { information_only: true }
              ),
              Dependabot::Dependency.new(
                name: "@dependabot-fixtures/npm-intermediate-dependency",
                package_manager: "npm_and_yarn",
                previous_requirements: [],
                previous_version: "0.0.1",
                requirements: [],
                version: "0.0.2"
              )
            ]
          )
        end
      end

      context "when a transitive dependency is locked by multiple top-level dependencies" do
        let(:dependency_files) { project_dependency_files("npm8/transitive_dependency_locked_by_multiple") }
        let(:registry_listing_url) { "https://registry.npmjs.org/transitive-dependency-locked-by-multiple" }

        it "correctly updates the transitive dependency" do
          expect(checker.send(:updated_dependencies_after_full_unlock)).to contain_exactly_including_metadata(
            Dependabot::Dependency.new(
              name: "@dependabot-fixtures/npm-parent-dependency",
              package_manager: "npm_and_yarn",
              previous_requirements: [{
                requirement: "2.0.1",
                file: "package.json",
                groups: ["dependencies"],
                source: {
                  type: "registry",
                  url: "https://registry.npmjs.org"
                }
              }],
              previous_version: "2.0.1",
              requirements: [{
                requirement: "2.0.2",
                file: "package.json",
                groups: ["dependencies"],
                source: {
                  type: "registry",
                  url: "https://registry.npmjs.org"
                }
              }],
              version: "2.0.2"
            ),
            Dependabot::Dependency.new(
              name: "@dependabot-fixtures/npm-parent-dependency-2",
              package_manager: "npm_and_yarn",
              previous_requirements: [{
                requirement: "2.1.0",
                file: "package.json",
                groups: ["dependencies"],
                source: {
                  type: "registry",
                  url: "https://registry.npmjs.org"
                }
              }],
              previous_version: "2.1.0",
              requirements: [{
                requirement: "2.1.1",
                file: "package.json",
                groups: ["dependencies"],
                source: {
                  type: "registry",
                  url: "https://registry.npmjs.org"
                }
              }],
              version: "2.1.1"
            ),
            Dependabot::Dependency.new(
              name: "@dependabot-fixtures/npm-parent-dependency-3",
              package_manager: "npm_and_yarn",
              previous_requirements: [{
                requirement: "2.0.0",
                file: "package.json",
                groups: ["dependencies"],
                source: {
                  type: "registry",
                  url: "https://registry.npmjs.org"
                }
              }],
              previous_version: "2.0.0",
              requirements: [{
                requirement: "3.0.0",
                file: "package.json",
                groups: ["dependencies"],
                source: {
                  type: "registry",
                  url: "https://registry.npmjs.org"
                }
              }],
              version: "3.0.0"
            ),
            Dependabot::Dependency.new(
              name: "@dependabot-fixtures/npm-transitive-dependency",
              package_manager: "npm_and_yarn",
              previous_requirements: [],
              previous_version: "1.0.0",
              requirements: [],
              version: "1.0.1",
              metadata: { information_only: true }
            )
          )
        end
      end

      context "when the vulnerable transitive dependency is removed as a result of updating its parent" do
        let(:dependency_files) { project_dependency_files("npm8/locked_transitive_dependency_removed") }
        let(:registry_listing_url) { "https://registry.npmjs.org/locked-transitive-dependency-removed" }

        it "correctly updates the parent dependency and removes the transitive because removal is enabled" do
          expect(checker.send(:updated_dependencies_after_full_unlock)).to contain_exactly_including_metadata(
            Dependabot::Dependency.new(
              name: "@dependabot-fixtures/npm-transitive-dependency",
              package_manager: "npm_and_yarn",
              previous_requirements: [],
              previous_version: "1.0.0",
              requirements: [],
              removed: true,
              metadata: { information_only: true }
            ),
            Dependabot::Dependency.new(
              name: "@dependabot-fixtures/npm-remove-dependency",
              package_manager: "npm_and_yarn",
              previous_requirements: [{
                requirement: "10.0.0",
                file: "package.json",
                groups: ["dependencies"],
                source: {
                  type: "registry",
                  url: "https://registry.npmjs.org"
                }
              }],
              previous_version: "10.0.0",
              requirements: [{
                requirement: "10.0.1",
                file: "package.json",
                groups: ["dependencies"],
                source: {
                  type: "registry",
                  url: "https://registry.npmjs.org"
                }
              }],
              version: "10.0.1"
            )
          )
        end
      end

      context "when a transitive dependency is able to update without unlocking its parent but is still vulnerable" do
        let(:dependency_files) { project_dependency_files("npm8/transitive_dependency_locked_but_updateable") }
        let(:registry_listing_url) { "https://registry.npmjs.org/transitive-dependency-locked-but-updateable" }

        let(:security_advisories) do
          [
            Dependabot::SecurityAdvisory.new(
              dependency_name: "@dependabot-fixtures/npm-transitive-dependency-with-more-versions",
              package_manager: "npm_and_yarn",
              vulnerable_versions: ["< 2.0.0"]
            )
          ]
        end
        let(:dependency_version) { "1.0.0" }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "@dependabot-fixtures/npm-transitive-dependency-with-more-versions",
            version: dependency_version,
            requirements: [],
            package_manager: "npm_and_yarn"
          )
        end

        it "correctly updates the transitive dependency by unlocking the parent" do
          expect(checker.send(:updated_dependencies_after_full_unlock)).to eq_including_metadata(
            [
              Dependabot::Dependency.new(
                name: "@dependabot-fixtures/npm-transitive-dependency-with-more-versions",
                package_manager: "npm_and_yarn",
                previous_requirements: [],
                previous_version: "1.0.0",
                requirements: [],
                version: "2.0.0",
                metadata: { information_only: true }
              ),
              Dependabot::Dependency.new(
                name: "@dependabot-fixtures/npm-parent-dependency-with-more-versions",
                package_manager: "npm_and_yarn",
                previous_requirements: [{
                  requirement: "^1.0.0",
                  file: "package.json",
                  groups: ["dependencies"],
                  source: {
                    type: "registry",
                    url: "https://registry.npmjs.org"
                  }
                }],
                previous_version: "1.0.0",
                requirements: [{
                  requirement: "^1.0.0",
                  file: "package.json",
                  groups: ["dependencies"],
                  source: {
                    type: "registry",
                    url: "https://registry.npmjs.org"
                  }
                }],
                version: "1.0.1"
              )
            ]
          )
        end
      end
    end

    context "when dealing with a security update for a duplicated dependency" do
      let(:dependency_files) { project_dependency_files("npm8/update_needed_across_two_versions") }
      let(:registry_listing_url) { "https://registry.npmjs.org/update_needed_across_two_versions" }
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: "@msgpack/msgpack",
            package_manager: "npm_and_yarn",
            vulnerable_versions: [">= 2.0.0, < 2.8.0", ">= 3.0.0, < 3.1.2"]
          )
        ]
      end
      let(:dependency_version) { "2.7.2" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "@msgpack/msgpack",
          version: dependency_version,
          requirements: [],
          package_manager: "npm_and_yarn"
        )
      end

      it "correctly updates the transitive dependency" do
        expect(checker.send(:updated_dependencies_after_full_unlock))
          .to eq_including_metadata(
            [
              Dependabot::Dependency.new(
                name: "@msgpack/msgpack",
                version: "2.8.0",
                package_manager: "npm_and_yarn",
                previous_version: "2.7.2",
                requirements: [{
                  requirement: "^2.8.0",
                  file: "package.json",
                  groups: ["dependencies"],
                  source: {
                    type: "registry",
                    url: "https://registry.npmjs.org"
                  }
                }],
                previous_requirements: [{
                  requirement: "^2.7.2",
                  file: "package.json",
                  groups: ["dependencies"],
                  source: {
                    type: "registry",
                    url: "https://registry.npmjs.org"
                  }
                }]
              ),
              Dependabot::Dependency.new(
                name: "@msgpack/msgpack",
                version: "3.1.3",
                package_manager: "npm_and_yarn",
                previous_version: "3.0.0",
                requirements: [],
                previous_requirements: []
              )
            ]
          )
      end
    end

    context "when fix_updates include a no-op update where target_version equals current_version" do
      let(:dependency_files) { project_dependency_files("npm8/locked_transitive_dependency") }
      let(:registry_listing_url) { "https://registry.npmjs.org/locked-transitive-dependency" }
      let(:dependency_version) { "1.0.0" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "@dependabot-fixtures/npm-transitive-dependency",
          version: dependency_version,
          requirements: [],
          package_manager: "npm_and_yarn"
        )
      end
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: "@dependabot-fixtures/npm-transitive-dependency",
            package_manager: "npm_and_yarn",
            vulnerable_versions: ["< 1.0.1"]
          )
        ]
      end

      before do
        allow(checker).to receive(:vulnerability_audit).and_return(vulnerability_audit_result)
      end

      context "when a fix_update has the same target and current version" do
        let(:vulnerability_audit_result) do
          build_vulnerability_audit(
            "fix_available" => true,
            "target_version" => "1.0.1",
            "fix_updates" => [
              {
                "dependency_name" => "@dependabot-fixtures/npm-parent-dependency",
                "current_version" => "2.0.0",
                "target_version" => "2.0.0",
                "top_level_ancestors" => ["@dependabot-fixtures/npm-parent-dependency"]
              }
            ],
            "top_level_ancestors" => ["@dependabot-fixtures/npm-parent-dependency"]
          )
        end

        it "skips the no-op fix_update and updates the target dependency directly" do
          result = checker.send(:updated_dependencies_after_full_unlock)
          expect(result.map(&:name)).to eq(["@dependabot-fixtures/npm-transitive-dependency"])
          expect(result.first.version).to eq("1.0.1")
          expect(result.first.metadata).to eq({})
        end
      end

      context "when there are both no-op and real fix_updates" do
        let(:vulnerability_audit_result) do
          build_vulnerability_audit(
            "fix_available" => true,
            "target_version" => "1.0.1",
            "fix_updates" => [
              {
                "dependency_name" => "@dependabot-fixtures/npm-parent-dependency",
                "current_version" => "2.0.0",
                "target_version" => "2.0.0",
                "top_level_ancestors" => ["@dependabot-fixtures/npm-parent-dependency"]
              },
              {
                "dependency_name" => "@dependabot-fixtures/npm-parent-dependency",
                "current_version" => "2.0.0",
                "target_version" => "2.0.2",
                "top_level_ancestors" => ["@dependabot-fixtures/npm-parent-dependency"]
              }
            ],
            "top_level_ancestors" => ["@dependabot-fixtures/npm-parent-dependency"]
          )
        end

        it "skips the no-op and includes the real update with information_only target" do
          result = checker.send(:updated_dependencies_after_full_unlock)
          dep_names = result.map(&:name)
          expect(dep_names).to include("@dependabot-fixtures/npm-transitive-dependency")
          expect(dep_names).to include("@dependabot-fixtures/npm-parent-dependency")

          target_dep = result.find { |d| d.name == "@dependabot-fixtures/npm-transitive-dependency" }
          parent_dep = result.find { |d| d.name == "@dependabot-fixtures/npm-parent-dependency" }

          expect(target_dep.metadata).to eq({ information_only: true })
          expect(parent_dep.version).to eq("2.0.2")
          expect(parent_dep.previous_version).to eq("2.0.0")
        end

        context "when bumping versions with a minor floor" do
          let(:requirements_update_strategy) { Dependabot::RequirementsUpdateStrategy::BumpVersionsMinorFloor }
          let(:dependency_files) do
            project_dependency_files("npm8/locked_transitive_dependency").each do |file|
              next unless file.name == "package.json"

              file.content = file.content.sub('npm-parent-dependency": "2.0.0"', 'npm-parent-dependency": "~2.0.0"')
            end
          end

          it "raises the parent's floor to the version with the fix" do
            result = checker.send(:updated_dependencies_after_full_unlock)
            parent_dep = result.find { |d| d.name == "@dependabot-fixtures/npm-parent-dependency" }

            expect(parent_dep.requirements.first.fetch(:requirement)).to eq("~2.0.2")
          end
        end
      end
    end
  end

  describe "#conflicting_dependencies" do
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

    let(:dependency_name) { "@dependabot-fixtures/npm-transitive-dependency" }
    let(:target_version) { "1.0.1" }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: dependency_name,
        version: dependency_version,
        requirements: [],
        package_manager: "npm_and_yarn"
      )
    end

    describe "with several locked versions of the dependency" do
      let(:dependency_files) { project_dependency_files("yarn/subdependency_all_versions") }
      let(:dependency_name) { "abind" }
      let(:dependency_version) { "1.0.5" }
      let(:locked_versions) { %w(1.0.5 1.0.6 2.0.1) }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: dependency_version,
          requirements: [],
          package_manager: "npm_and_yarn",
          metadata: {
            all_versions: locked_versions.map do |v|
              Dependabot::Dependency.new(
                name: dependency_name, version: v, requirements: [], package_manager: "npm_and_yarn"
              )
            end
          }
        )
      end
      let(:vulnerable_versions) { ["< 1.0.9"] }
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "npm_and_yarn",
            vulnerable_versions: vulnerable_versions
          )
        ]
      end
      let(:lowest_fix) { "1.0.9" }
      let(:registry_response) { "{}" }
      let(:blockers) { checker.conflicting_dependencies.map { |c| c["name"] } }

      before do
        allow(Dependabot::Experiments).to receive(:enabled?)
          .with(:enable_yarn_berry_conflicting_dependencies).and_return(true)
        allow(checker).to receive(:lowest_security_fix_version)
          .and_return(Dependabot::NpmAndYarn::Version.new(lowest_fix))
      end

      it "keeps blockers of every vulnerable version and drops those of unaffected versions" do
        expect(blockers).to contain_exactly("pin")
      end

      context "when the fix crosses major versions into another vulnerable instance" do
        let(:vulnerable_versions) { ["< 2.0.9"] }
        let(:lowest_fix) { "2.0.9" }

        it "keeps blockers of the source release line" do
          expect(blockers).to contain_exactly("old", "pin")
        end
      end

      context "when the representative version is a git commit SHA" do
        let(:dependency_version) { "d9a1b2c3e4f5a6b7c8d9e0f1a2b3c4d5e6f7a8b9" }
        let(:vulnerable_versions) { ["< 1.0.9", ">= 2.0.0, < 2.0.9"] }

        it "ignores the SHA when selecting release lines" do
          expect { blockers }.not_to raise_error
        end
      end

      context "when the lockfile keeps a v prefix on the locked version" do
        let(:dependency_files) do
          project_dependency_files("yarn/subdependency_all_versions").map do |file|
            next file unless file.name == "yarn.lock"

            file.content = file.content.sub('version "1.0.5"', 'version "v1.0.5"')
            file
          end
        end

        it "still reports blockers of the affected instance" do
          expect(blockers).to contain_exactly("pin")
        end
      end

      context "when the fix crosses minor versions of a 0.x release" do
        let(:dependency_files) { project_dependency_files("yarn/subdependency_all_versions_zero_major") }
        let(:dependency_version) { "0.1.5" }
        let(:locked_versions) { %w(0.1.5 0.2.1 0.3.0) }
        let(:vulnerable_versions) { ["< 0.2.9"] }
        let(:lowest_fix) { "0.2.9" }

        it "keeps the source minor line and excludes unrelated minors" do
          expect(blockers).to contain_exactly("old")
        end
      end

      context "when the experiment is disabled" do
        before do
          allow(Dependabot::Experiments).to receive(:enabled?)
            .with(:enable_yarn_berry_conflicting_dependencies).and_return(false)
        end

        it "keeps reporting blockers of every locked version" do
          expect(blockers).to contain_exactly("pin", "mid")
        end
      end

      context "when the dependency has no version" do
        let(:dependency_version) { nil }

        it "still scopes to the target's release line" do
          expect(blockers).to contain_exactly("pin")
        end
      end

      context "when no locked version is vulnerable" do
        let(:vulnerable_versions) { ["< 0.1.0"] }
        let(:lowest_fix) { "3.0.0" }

        it "falls back to checking every locked version" do
          expect(blockers).to contain_exactly("old", "pin", "mid")
        end
      end
    end

    context "with a conflicting dependency" do
      let(:dependency_files) { project_dependency_files("npm8/locked_transitive_dependency") }
      let(:dependency_version) { "1.0.0" }

      it "delegates to the ConflictingDependencyResolver and explains the conflict" do
        expect(described_class::ConflictingDependencyResolver)
          .to receive(:new)
          .with(
            dependency_files: dependency_files,
            credentials: credentials
          ).and_call_original

        conflicting_dependencies_result = checker.send(:conflicting_dependencies)

        expect(conflicting_dependencies_result.count).to eq(1)
        expect(conflicting_dependencies_result.first)
          .to eq(
            "explanation" => "@dependabot-fixtures/npm-parent-dependency@2.0.0 requires " \
                             "@dependabot-fixtures/npm-transitive-dependency@1.0.0 via " \
                             "@dependabot-fixtures/npm-intermediate-dependency@0.0.1",
            "name" => "@dependabot-fixtures/npm-intermediate-dependency",
            "requirement" => "1.0.0",
            "version" => "0.0.1"
          )
      end
    end

    context "with a locking parent dependency and an unsatisfiable vulnerability" do
      let(:dependency_files) { project_dependency_files("npm8/transitive_dependency_locked_by_parent") }
      let(:dependency_version) { "1.0.0" }
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: "@dependabot-fixtures/npm-transitive-dependency",
            package_manager: "npm_and_yarn",
            vulnerable_versions: ["< 1.0.1"]
          )
        ]
      end

      it "delegates to the ConflictingDependencyResolver and VulnerabilityAuditor and explains the conflict" do
        expect(described_class::ConflictingDependencyResolver)
          .to receive(:new)
          .with(
            dependency_files: dependency_files,
            credentials: credentials
          ).and_call_original

        expect(described_class::VulnerabilityAuditor)
          .to receive(:new)
          .with(
            dependency_files: dependency_files,
            credentials: credentials
          ).and_call_original

        checker.send(:vulnerability_audit)
        conflicting_dependencies_result = checker.send(:conflicting_dependencies)

        expect(conflicting_dependencies_result.count).to eq(2)

        expect(conflicting_dependencies_result.first)
          .to eq(
            "explanation" => "@dependabot-fixtures/npm-parent-dependency-5@1.0.0 requires " \
                             "@dependabot-fixtures/npm-transitive-dependency@1.0.0 via " \
                             "@dependabot-fixtures/npm-intermediate-dependency@0.0.1",
            "name" => "@dependabot-fixtures/npm-intermediate-dependency",
            "requirement" => "1.0.0",
            "version" => "0.0.1"
          )

        expect(conflicting_dependencies_result.last)
          .to eq(
            "dependency_name" => "@dependabot-fixtures/npm-transitive-dependency",
            "explanation" =>
              "@dependabot-fixtures/npm-transitive-dependency can't be automatically updated to a " \
              "non-vulnerable version. The following top-level dependencies still require a vulnerable " \
              "@dependabot-fixtures/npm-transitive-dependency and need to be updated:\n" \
              "  - @dependabot-fixtures/npm-parent-dependency-5: requires " \
              "@dependabot-fixtures/npm-transitive-dependency@1.0.0 " \
              "(via @dependabot-fixtures/npm-intermediate-dependency@0.0.1)\n\n" \
              "To resolve this, update @dependabot-fixtures/npm-parent-dependency-5 to a release that depends " \
              "on a non-vulnerable @dependabot-fixtures/npm-transitive-dependency, or add an " \
              "override/resolution pinning @dependabot-fixtures/npm-transitive-dependency to a non-vulnerable " \
              "version.",
            "fix_available" => false,
            "fix_updates" => [],
            "top_level_ancestors" => [],
            "blocking_dependencies" => [
              {
                "name" => "@dependabot-fixtures/npm-intermediate-dependency",
                "version" => "0.0.1",
                "requirement" => "1.0.0",
                "top_level_ancestor" => "@dependabot-fixtures/npm-parent-dependency-5"
              }
            ]
          )
      end
    end

    context "with a conflicting dependency and an unsatisfiable vulnerability" do
      let(:dependency_files) { project_dependency_files("npm8/locked_transitive_dependency") }
      let(:dependency_version) { "1.0.0" }
      let(:target_version) { "1.0.1" }
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: "@dependabot-fixtures/npm-transitive-dependency",
            package_manager: "npm_and_yarn",
            vulnerable_versions: ["< 1.0.2"]
          )
        ]
      end

      it "delegates to the ConflictingDependencyResolver and VulnerabilityAuditor and explains the conflict" do
        expect(described_class::ConflictingDependencyResolver)
          .to receive(:new)
          .with(
            dependency_files: dependency_files,
            credentials: credentials
          ).and_call_original

        expect(described_class::VulnerabilityAuditor)
          .to receive(:new)
          .with(
            dependency_files: dependency_files,
            credentials: credentials
          ).and_call_original

        checker.send(:vulnerability_audit)
        conflicting_dependencies_result = checker.send(:conflicting_dependencies)

        expect(conflicting_dependencies_result.count).to eq(2)

        expect(conflicting_dependencies_result.first)
          .to eq(
            "explanation" => "@dependabot-fixtures/npm-parent-dependency@2.0.0 requires " \
                             "@dependabot-fixtures/npm-transitive-dependency@1.0.0 via " \
                             "@dependabot-fixtures/npm-intermediate-dependency@0.0.1",
            "name" => "@dependabot-fixtures/npm-intermediate-dependency",
            "requirement" => "1.0.0",
            "version" => "0.0.1"
          )

        expect(conflicting_dependencies_result.last)
          .to eq(
            "dependency_name" => "@dependabot-fixtures/npm-transitive-dependency",
            "explanation" =>
              "A patched version exists for " \
              "@dependabot-fixtures/npm-transitive-dependency, but the " \
              "available update path still resolves it to 1.0.0",
            "fix_available" => false,
            "fix_updates" => [],
            "top_level_ancestors" => [],
            "blocking_dependencies" => [
              {
                "name" => "@dependabot-fixtures/npm-intermediate-dependency",
                "version" => "0.0.1",
                "requirement" => "1.0.0",
                "top_level_ancestor" => "@dependabot-fixtures/npm-parent-dependency"
              }
            ]
          )
      end
    end
  end

  context "when types dependency specified" do
    let(:dependency_name) { "jquery" }
    let(:dependency_files) { project_dependency_files("yarn/ts_fully_typed") }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: dependency_name,
        version: "3.4",
        requirements: dependency_requirements,
        package_manager: "npm_and_yarn"
      )
    end
    let(:dependency_requirements) do
      [{
        file: "yarn.lock",
        requirement: "3.4",
        groups: [],
        source: nil
      }]
    end
    let(:target_version) { "3.6.0" }
    let(:types_listing_url) { "https://registry.yarnpkg.com/@types%2Fjquery" }
    let(:types_response) do
      fixture("npm_responses", "types_jquery.json")
    end

    before do
      stub_request(:get, registry_listing_url + "/latest")
        .to_return(status: 200, body: "{}")
      stub_request(:get, types_listing_url)
        .to_return(status: 200, body: types_response)
      stub_request(:get, types_listing_url + "/latest")
        .to_return(status: 200, body: "{}")
      stub_request(:get, types_listing_url + "/3.3.10")
        .to_return(status: 200)
      stub_request(:get, types_listing_url + "/3.5.14")
        .to_return(status: 200)
    end

    it "returns both dependencies for update" do
      updated_deps = checker.updated_dependencies(requirements_to_unlock: :all)
      expect(updated_deps.first.version).to eq("3.6.0")
      expect(updated_deps.length).to eq(2)
      expect(updated_deps.last.version).to eq("3.5.14")
    end

    context "with a security advisory" do
      before do
        stub_request(:head, "#{registry_base}/#{dependency_name}/-/#{unscoped_dependency_name}-3.4.1.tgz")
          .to_return(status: 200)
      end

      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: "jquery",
            package_manager: "npm_and_yarn",
            vulnerable_versions: ["<=3.4.0"]
          )
        ]
      end

      it "returns both dependencies for update" do
        updated_deps = checker.updated_dependencies(requirements_to_unlock: :own)
        expect(updated_deps.first.version).to eq("3.4.1")
        updated_deps = checker.updated_dependencies(requirements_to_unlock: :all)
        expect(updated_deps.length).to eq(2)
        expect(updated_deps.last.version).to eq("3.5.14")
      end

      context "with a pnpm native cooldown and a young types companion" do
        let(:dependency_files) do
          project_dependency_files("pnpm/ts_fully_typed") +
            [Dependabot::DependencyFile.new(name: "pnpm-workspace.yaml", content: "minimumReleaseAge: 10080\n")]
        end
        let(:dependency_requirements) do
          [{ file: "package.json", requirement: "3.4", groups: ["dependencies"], source: nil }]
        end
        let(:types_listing_url) { "https://registry.npmjs.org/@types%2Fjquery" }
        let(:types_response) do
          response = JSON.parse(super())
          response["time"]["3.5.14"] = (Time.now.utc - (24 * 60 * 60)).iso8601
          response.to_json
        end

        before do
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_return("")
          stub_request(:head, %r{\Ahttps://registry\.npmjs\.org/@types/jquery/-/jquery-})
            .to_return(status: 200)
        end

        it "includes the young companion in the full-unlock security update" do
          updates = checker.updated_dependencies(requirements_to_unlock: :all)

          expect(updates.map { |dep| [dep.name, dep.version] })
            .to include(["@types/jquery", "3.5.14"])
        end
      end
    end
  end

  context "when types dependency is not specified" do
    let(:dependency_name) { "jquery" }
    let(:dependency_files) { project_dependency_files("yarn/ts_missing_types") }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: dependency_name,
        version: "3.4",
        requirements: dependency_requirements,
        package_manager: "npm_and_yarn"
      )
    end
    let(:dependency_requirements) do
      [{
        file: "package.json",
        requirement: "^3.4",
        groups: [],
        source: nil
      }]
    end
    let(:target_version) { "3.6.0" }

    before do
      stub_request(:get, registry_listing_url + "/latest")
        .to_return(status: 200, body: "{}")
    end

    it "returns only one dependency" do
      updated_deps = checker.updated_dependencies(requirements_to_unlock: :own)
      expect(updated_deps.first.version).to eq("3.6.0")
      expect(updated_deps.length).to eq(1)
    end
  end

  context "when no update to @types available" do
    let(:dependency_name) { "jquery" }
    let(:dependency_files) { project_dependency_files("yarn/ts_no_type_update") }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: dependency_name,
        version: "3.5",
        requirements: dependency_requirements,
        package_manager: "npm_and_yarn"
      )
    end
    let(:dependency_requirements) do
      [{
        file: "package.json",
        requirement: "^3.5",
        groups: [],
        source: nil
      }]
    end
    let(:target_version) { "3.6.0" }
    let(:types_listing_url) { "https://registry.yarnpkg.com/@types%2Fjquery" }
    let(:types_response) do
      fixture("npm_responses", "types_jquery.json")
    end

    before do
      stub_request(:get, registry_listing_url + "/latest")
        .to_return(status: 200, body: "{}")
      stub_request(:get, types_listing_url)
        .to_return(status: 200, body: types_response)
      stub_request(:get, types_listing_url + "/latest")
        .to_return(status: 200, body: "{}")
      stub_request(:get, types_listing_url + "/3.5.14")
        .to_return(status: 200)
    end

    it "only updates original package" do
      updated_deps = checker.updated_dependencies(requirements_to_unlock: :all)
      expect(updated_deps.first.version).to eq("3.6.0")
      expect(updated_deps.length).to eq(1)
    end
  end

  context "when types is a normal dependency" do
    let(:dependency_name) { "node-forge" }
    let(:dependency_files) { project_dependency_files("yarn/ts_fully_typed") }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: dependency_name,
        version: "1.0.0",
        requirements: dependency_requirements,
        package_manager: "npm_and_yarn"
      )
    end
    let(:dependency_requirements) do
      [{
        file: "package.json",
        requirement: "^1.0.0",
        groups: [],
        source: nil
      }]
    end
    let(:target_version) { "1.3.1" }
    let(:types_listing_url) { "https://registry.yarnpkg.com/@types%2Fnode-forge" }
    let(:types_response) do
      fixture("npm_responses", "types_node-forge.json")
    end

    before do
      stub_request(:get, registry_listing_url + "/latest")
        .to_return(status: 200, body: "{}")
      stub_request(:get, types_listing_url)
        .to_return(status: 200, body: types_response)
      stub_request(:get, types_listing_url + "/latest")
        .to_return(status: 200, body: "{}")
      stub_request(:get, types_listing_url + "/1.0.0")
        .to_return(status: 200)
      stub_request(:get, types_listing_url + "/1.0.1")
        .to_return(status: 200)
    end

    it "returns 2 dependencies to update" do
      updated_deps = checker.updated_dependencies(requirements_to_unlock: :all)
      expect(updated_deps.first.version).to eq("1.3.1")
      expect(updated_deps.length).to eq(2)
      expect(updated_deps.last.version).to eq("1.0.1")
    end
  end

  context "when types dependency is checked and updated original package exists" do
    let(:registry_listing_url) { "https://registry.yarnpkg.com/node-forge" }
    let(:dependency_files) { project_dependency_files("yarn/ts_fully_typed") }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "@types/node-forge",
        version: "1.0.0",
        requirements: dependency_requirements,
        package_manager: "npm_and_yarn"
      )
    end
    let(:dependency_requirements) do
      [{
        file: "package.json",
        requirement: "^1.0.0",
        groups: [],
        source: nil
      }]
    end
    let(:registry_response) do
      fixture("npm_responses", "node-forge.json")
    end
    let(:types_listing_url) { "https://registry.npmjs.org/@types%2Fnode-forge" }
    let(:types_response) do
      fixture("npm_responses", "types_node-forge.json")
    end

    before do
      stub_request(:get, registry_listing_url)
        .to_return(status: 200, body: registry_response)
      stub_request(:get, registry_listing_url + "/latest")
        .to_return(status: 200, body: "{}")
      stub_request(:get, registry_listing_url + "/1.3.1")
        .to_return(status: 200)
      stub_request(:get, types_listing_url)
        .to_return(status: 200, body: types_response)
      stub_request(:head, "https://registry.npmjs.org/@types/node-forge/-/node-forge-1.0.1.tgz")
        .to_return(status: 200)
    end

    it "returns 0 dependencies to update" do
      updated_deps = checker.updated_dependencies(requirements_to_unlock: :all)
      expect(updated_deps.length).to eq(0)
    end
  end

  context "when yarn berry subdependency is present" do
    let(:project_name) { "yarn_berry/subdependency" }
    let(:repo_contents_path) { build_tmp_repo(project_name, path: "projects") }
    let(:dependency_name) { "is-stream" }
    let(:target_version) { "3.0.0" }
    let(:dependency_files) { project_dependency_files("yarn_berry/subdependency") }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: dependency_name,
        version: "1.0.1",
        requirements: [],
        package_manager: "npm_and_yarn"
      )
    end

    it "returns 1 dependencies to update to the correct version" do
      updated_deps = checker.updated_dependencies(requirements_to_unlock: :own)
      expect(updated_deps.length).to eq(1)
      expect(updated_deps[0].version).to eq("1.1.0")
      expect(updated_deps[0].name).to eq("is-stream")
    end
  end

  context "when yarn berry subdependency is present with subdependency metadata" do
    let(:project_name) { "yarn_berry/subdependency" }
    let(:repo_contents_path) { build_tmp_repo(project_name, path: "projects") }
    let(:dependency_name) { "is-stream" }
    let(:target_version) { "3.0.0" }
    let(:dependency_files) { project_dependency_files("yarn_berry/subdependency") }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: dependency_name,
        version: "1.0.1",
        requirements: [],
        package_manager: "npm_and_yarn",
        subdependency_metadata: [{ production: false }]
      )
    end

    it "returns 1 dependencies to update to the correct version" do
      updated_deps = checker.updated_dependencies(requirements_to_unlock: :own)
      expect(updated_deps.length).to eq(1)
      expect(updated_deps[0].version).to eq("1.1.0")
      expect(updated_deps[0].name).to eq("is-stream")
    end
  end

  describe "pnpm minimumReleaseAge cooldown" do
    before do
      allow(Dependabot.logger).to receive(:info).and_call_original
    end

    let(:workspace_yaml) { "minimumReleaseAge: 10080\n" }
    let(:workspace_yaml_name) { "pnpm-workspace.yaml" }
    let(:dependency_files) do
      project_dependency_files("npm6/no_lockfile") +
        project_dependency_files("pnpm/peer_dependency").select { |file| file.name == "pnpm-lock.yaml" } +
        [Dependabot::DependencyFile.new(name: workspace_yaml_name, content: workspace_yaml)]
    end

    it "creates a cooldown from the window, converted from minutes to days" do
      expect(Dependabot.logger).to receive(:info).with(
        "pnpm-workspace.yaml minimumReleaseAge (10080 minutes, 7 days) is applied as the cooldown because " \
        "no dependabot.yml cooldown is configured."
      )
      expect(checker.update_cooldown).to be_a(Dependabot::Package::ReleaseCooldownOptions)
      expect(checker.update_cooldown.default_days).to eq(7)
    end

    [
      ["neither source is set", nil, nil, nil],
      ["only pnpm sets a short window", 1440, nil, 1],
      ["only dependabot.yml sets a short cooldown", nil, 1, 1],
      ["pnpm sets the higher of two short windows", 2880, 1, 2],
      ["dependabot.yml sets the higher of two short windows", 1440, 2, 2],
      ["both sources set the same short window", 1440, 1, 1],
      ["pnpm explicitly disables the window", 0, nil, nil],
      ["pnpm disables its window but dependabot.yml sets a cooldown", 0, 1, 1],
      ["dependabot.yml explicitly disables the cooldown", nil, 0, 0],
      ["an existing three-day cooldown exceeds the native window", 1440, 3, 3],
      ["a zero native window accompanies an existing three-day cooldown", 0, 3, 3]
    ].each do |description, minutes, cooldown_days, expected_days|
      context "when #{description}" do
        let(:workspace_yaml) { minutes.nil? ? "packages: []\n" : "minimumReleaseAge: #{minutes}\n" }
        let(:update_cooldown) do
          Dependabot::Package::ReleaseCooldownOptions.new(default_days: cooldown_days) unless cooldown_days.nil?
        end

        it "applies the native floor to the cooldown supplied to the checker" do
          expect(checker.update_cooldown&.default_days).to eq(expected_days)
        end
      end
    end

    [
      ["last value is higher", "minimumReleaseAge: 1440\nminimumReleaseAge: 4320\n", 3],
      ["last value is lower", "minimumReleaseAge: 4320\nminimumReleaseAge: 1440\n", 1],
      ["last value disables the gate", "minimumReleaseAge: 4320\nminimumReleaseAge: 0\n", nil],
      ["last value is non-numeric", "minimumReleaseAge: 4320\nminimumReleaseAge: soon\n", nil],
      ["value is quoted with a comment", "\"minimumReleaseAge\": '2880' # two days\n", 2]
    ].each do |description, content, expected_days|
      context "when the #{description}" do
        let(:workspace_yaml) { content }

        it "uses the same parsing as the lockfile updater" do
          expect(checker.update_cooldown&.default_days).to eq(expected_days)
        end
      end
    end

    context "when workspace files configure different windows" do
      let(:dependency_files) do
        super() + [Dependabot::DependencyFile.new(
          name: "../pnpm-workspace.yaml",
          content: "minimumReleaseAge: 20160\n"
        )]
      end

      it "uses the longest window across the files" do
        expect(checker.update_cooldown.default_days).to eq(14)
      end

      context "when one file has an unreadable window" do
        let(:workspace_yaml) { "minimumReleaseAge: soon\n" }

        it "does not discard the other file's numeric window" do
          expect(checker.update_cooldown.default_days).to eq(14)
        end
      end
    end

    context "when the window is not a whole number of days" do
      let(:workspace_yaml) { "minimumReleaseAge: 1500\n" }

      it "rounds up so a version younger than the window is not picked" do
        expect(checker.update_cooldown.default_days).to eq(2)
      end
    end

    context "when the workspace uses flow-style YAML" do
      let(:workspace_yaml) { "{ minimumReleaseAge: 5760 }" }
      let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 3) }

      it "raises the supplied cooldown to the native window" do
        expect(checker.update_cooldown.default_days).to eq(4)
      end
    end

    context "when npm configuration accompanies a pnpm workspace" do
      let(:workspace_yaml) { "minimumReleaseAge: 2880\n" }
      let(:dependency_files) do
        super() + [Dependabot::DependencyFile.new(name: ".npmrc", content: "min-release-age=30\n")]
      end

      it "does not apply npm's release-age policy to pnpm" do
        expect(checker.update_cooldown.default_days).to eq(2)
      end

      context "when pnpm has no native window and npm disables its gate" do
        let(:workspace_yaml) { "packages: []\n" }
        let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 3) }
        let(:dependency_files) do
          project_dependency_files("pnpm/peer_dependency") +
            [Dependabot::DependencyFile.new(name: ".npmrc", content: "min-release-age=0\n")]
        end

        it "does not disable the supplied pnpm cooldown" do
          expect(checker.update_cooldown).to equal(update_cooldown)
        end
      end
    end

    context "when the workspace file is in an ancestor directory" do
      let(:workspace_yaml_name) { "../pnpm-workspace.yaml" }

      it "reads it" do
        expect(checker.update_cooldown.default_days).to eq(7)
      end
    end

    context "when the value is not a plain number" do
      let(:workspace_yaml) { "minimumReleaseAge: soon\n" }

      it "leaves the window to pnpm" do
        expect(checker.update_cooldown).to be_nil
      end
    end

    context "when this is a security update" do
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency.name,
            package_manager: "npm_and_yarn",
            vulnerable_versions: ["< 99.0.0"]
          )
        ]
      end

      it "does not apply the window, so a fix is never held back by it" do
        expect(Dependabot.logger).to receive(:info).with(
          "pnpm-workspace.yaml minimumReleaseAge (10080 minutes, 7 days) is bypassed for this security update."
        )
        expect(checker.update_cooldown).to be_nil
      end
    end

    context "when a dependabot.yml cooldown is longer" do
      let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 14) }

      it "keeps the longer cooldown and logs no warning" do
        expect(Dependabot.logger).not_to receive(:warn)
        expect(Dependabot.logger).to receive(:info).with(
          "pnpm-workspace.yaml minimumReleaseAge (10080 minutes, 7 days) is already satisfied by all " \
          "dependabot.yml update_cooldown values; the dependabot.yml cooldown is used."
        )
        expect(checker.update_cooldown.default_days).to eq(14)
      end
    end

    context "when a dependabot.yml cooldown is shorter" do
      let(:update_cooldown) do
        Dependabot::Package::ReleaseCooldownOptions.new(default_days: 1, semver_patch_days: 0)
      end

      it "raises every field to the window and says so" do
        allow(Dependabot.logger).to receive(:warn)
        expect(Dependabot.logger).to receive(:warn)
          .with(/minimumReleaseAge \(10080 minutes, 7 days\) acts as a minimum floor/)
        %w(default_days semver_major_days semver_minor_days semver_patch_days).each do |field|
          expect(Dependabot.logger).to receive(:warn).with(
            "pnpm-workspace.yaml minimumReleaseAge (10080 minutes, 7 days) overrides dependabot.yml #{field} " \
            "(1 days) because it would cause pnpm to reject the selected version."
          )
        end

        expect(checker.update_cooldown.default_days).to eq(7)
        expect(checker.update_cooldown.semver_major_days).to eq(7)
        expect(checker.update_cooldown.semver_minor_days).to eq(7)
        expect(checker.update_cooldown.semver_patch_days).to eq(7)
      end
    end

    context "when only some cooldown fields are below the pnpm window" do
      let(:workspace_yaml) { "minimumReleaseAge: 4320\n" }
      let(:update_cooldown) do
        Dependabot::Package::ReleaseCooldownOptions.new(
          default_days: 10, semver_major_days: 14, semver_minor_days: 5, semver_patch_days: 1
        )
      end

      it "raises only the fields below the native floor" do
        expect(checker.update_cooldown.default_days).to eq(10)
        expect(checker.update_cooldown.semver_major_days).to eq(14)
        expect(checker.update_cooldown.semver_minor_days).to eq(5)
        expect(checker.update_cooldown.semver_patch_days).to eq(3)
      end
    end

    context "when include/exclude patterns accompany a native window" do
      let(:update_cooldown) do
        Dependabot::Package::ReleaseCooldownOptions.new(
          default_days: 14, include: ["lodash"], exclude: ["etag"]
        )
      end

      it "reports the native floor independently of Dependabot patterns and logs why" do
        expect(Dependabot.logger).to receive(:warn).with(
          "pnpm-workspace.yaml minimumReleaseAge applies independently of dependabot.yml cooldown " \
          "include/exclude patterns; native minimumReleaseAgeExclude exemptions are preserved."
        )
        expect(checker.update_cooldown.include).to be_empty
        expect(checker.update_cooldown.exclude).to be_empty
        expect(checker.update_cooldown.default_days).to eq(14)
      end
    end

    context "when selecting a version with both cooldown sources" do
      let(:workspace_yaml) { "minimumReleaseAge: 2880\n" }
      let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 1) }
      let(:registry_response) do
        response = JSON.parse(super())
        response["time"]["1.7.0"] = (Time.now.utc - (36 * 60 * 60)).iso8601
        response["time"]["1.6.0"] = (Time.now.utc - (4 * 24 * 60 * 60)).iso8601
        response.to_json
      end

      before do
        stub_request(:head, "#{registry_base}/#{dependency_name}/-/#{unscoped_dependency_name}-1.6.0.tgz")
          .to_return(status: 200)
      end

      it "does not select a version younger than the higher native window" do
        expect(checker.latest_version).to eq(Dependabot::NpmAndYarn::Version.new("1.6.0"))
      end

      context "when the dependabot.yml cooldown is higher" do
        let(:workspace_yaml) { "minimumReleaseAge: 1440\n" }
        let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 2) }

        it "does not select a version younger than the higher Dependabot cooldown" do
          expect(checker.latest_version).to eq(Dependabot::NpmAndYarn::Version.new("1.6.0"))
        end
      end

      context "when pnpm sets a one-day window and the caller supplies no cooldown" do
        let(:workspace_yaml) { "minimumReleaseAge: 1440\n" }
        let(:update_cooldown) { nil }

        it "allows a version released less than three days ago" do
          expect(checker.latest_version).to eq(Dependabot::NpmAndYarn::Version.new("1.7.0"))
        end
      end

      context "when only dependabot.yml sets a one-day cooldown" do
        let(:workspace_yaml) { "packages: []\n" }

        it "allows a version released less than three days ago" do
          expect(checker.latest_version).to eq(Dependabot::NpmAndYarn::Version.new("1.7.0"))
        end
      end

      [
        "etag", "et*", "etag@1.7.0", "etag@1.5.0 || 1.7.0"
      ].each do |exemption|
        context "when pnpm exempts #{exemption}" do
          let(:workspace_yaml) do
            "minimumReleaseAge: 10080\nminimumReleaseAgeExclude:\n  - '#{exemption}'\n"
          end
          let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 0) }
          let(:registry_response) do
            response = JSON.parse(super())
            response["time"]["1.6.0"] = (Time.now.utc - (10 * 24 * 60 * 60)).iso8601
            response.to_json
          end

          it "allows the exempt young release" do
            expect(checker.latest_version.to_s).to eq("1.7.0")
          end

          context "when Dependabot has its own cooldown" do
            let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 2) }

            it "still enforces the Dependabot cooldown on the exempt release" do
              expect(checker.latest_version.to_s).to eq("1.6.0")
            end
          end

          context "when Dependabot excludes the package" do
            let(:update_cooldown) do
              Dependabot::Package::ReleaseCooldownOptions.new(default_days: 10, exclude: ["etag"])
            end

            it "does not reintroduce Dependabot's excluded cooldown" do
              expect(checker.latest_version.to_s).to eq("1.7.0")
            end
          end
        end
      end

      context "when pnpm exempts a different version" do
        let(:workspace_yaml) { "{ minimumReleaseAge: 4320, minimumReleaseAgeExclude: ['etag@1.6.0'] }" }
        let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 0) }

        it "keeps the native floor on the unexempt young release" do
          expect(checker.latest_version.to_s).to eq("1.6.0")
        end

        context "when another workspace file still requires a release-age window" do
          let(:workspace_yaml) { "{ minimumReleaseAge: 10080, minimumReleaseAgeExclude: [etag] }" }
          let(:dependency_files) do
            super() + [Dependabot::DependencyFile.new(
              name: "../pnpm-workspace.yaml", content: "minimumReleaseAge: 2880\n"
            )]
          end

          it "does not extend one file's exemption to another file's policy" do
            expect(checker.latest_version.to_s).to eq("1.6.0")
          end
        end
      end

      context "when only Dependabot excludes the package" do
        let(:update_cooldown) do
          Dependabot::Package::ReleaseCooldownOptions.new(default_days: 10, exclude: ["etag"])
        end

        it "still applies pnpm's native window" do
          expect(checker.latest_version.to_s).to eq("1.6.0")
        end
      end
    end
  end

  describe "npmrc min-release-age cooldown" do
    let(:dependency_files) { project_dependency_files("npm6/npmrc_min_release_age") }

    context "when the project selects pnpm only through engines" do
      let(:dependency_files) do
        [
          Dependabot::DependencyFile.new(name: "package.json", content: { "engines" => { "pnpm" => ">=10" } }.to_json),
          Dependabot::DependencyFile.new(name: ".npmrc", content: "min-release-age=30\n")
        ]
      end
      let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 3) }

      it "does not apply npm's native gate" do
        expect(checker.update_cooldown).to equal(update_cooldown)
      end
    end

    it "creates a cooldown from the npmrc min-release-age value" do
      expect(checker.update_cooldown).to be_a(Dependabot::Package::ReleaseCooldownOptions)
      expect(checker.update_cooldown.default_days).to eq(3)
    end

    it "logs that the npmrc value is applied because no dependabot.yml cooldown is set" do
      allow(Dependabot.logger).to receive(:info)

      checker

      expect(Dependabot.logger).to have_received(:info).with(
        ".npmrc min-release-age (3 days) is applied as the cooldown because no dependabot.yml cooldown is configured."
      )
    end

    context "when .npmrc sets min-release-age more than once" do
      let(:dependency_files) do
        project_dependency_files("npm6/npmrc_min_release_age").reject { |f| f.name == ".npmrc" } +
          [Dependabot::DependencyFile.new(name: ".npmrc", content: "min-release-age=3\nmin-release-age=30\n")]
      end

      it "uses the last value, which is the one npm enforces" do
        expect(checker.update_cooldown.default_days).to eq(30)
      end
    end

    context "when several .npmrc files set different values" do
      let(:dependency_files) do
        project_dependency_files("npm6/npmrc_min_release_age").reject { |f| f.name == ".npmrc" } +
          [
            Dependabot::DependencyFile.new(name: ".npmrc", content: "min-release-age=3\n"),
            Dependabot::DependencyFile.new(name: "packages/app/.npmrc", content: "min-release-age=14\n")
          ]
      end

      it "uses the highest value" do
        expect(checker.update_cooldown.default_days).to eq(14)
      end
    end

    context "when min-release-age has a quoted value and a trailing comment" do
      let(:dependency_files) do
        project_dependency_files("npm6/npmrc_min_release_age").reject { |f| f.name == ".npmrc" } +
          [Dependabot::DependencyFile.new(name: ".npmrc", content: "min-release-age=\"5\" # a few days\n")]
      end

      it "parses the value" do
        expect(checker.update_cooldown.default_days).to eq(5)
      end
    end

    context "when min-release-age is not a number" do
      let(:dependency_files) do
        project_dependency_files("npm6/npmrc_min_release_age").reject { |f| f.name == ".npmrc" } +
          [Dependabot::DependencyFile.new(name: ".npmrc", content: "min-release-age=soon\n")]
      end

      it "does not apply a cooldown" do
        expect(checker.update_cooldown).to be_nil
      end
    end

    context "when one .npmrc has a numeric value and another has a non-numeric value" do
      let(:dependency_files) do
        project_dependency_files("npm6/npmrc_min_release_age").reject { |f| f.name == ".npmrc" } +
          npmrc_files
      end
      let(:npmrc_files) do
        [
          Dependabot::DependencyFile.new(name: ".npmrc", content: "min-release-age=30\n"),
          Dependabot::DependencyFile.new(name: "packages/app/.npmrc", content: "min-release-age=soon\n")
        ]
      end

      it "keeps the numeric gate instead of discarding it" do
        expect(checker.update_cooldown.default_days).to eq(30)
      end

      context "when the non-numeric file comes first" do
        let(:npmrc_files) { super().reverse }

        it "keeps the numeric gate" do
          expect(checker.update_cooldown.default_days).to eq(30)
        end
      end
    end

    context "when .npmrc does not set min-release-age" do
      let(:dependency_files) do
        project_dependency_files("npm6/npmrc_min_release_age").reject { |f| f.name == ".npmrc" } +
          [Dependabot::DependencyFile.new(name: ".npmrc", content: "registry=https://registry.npmjs.org/\n")]
      end

      it "does not apply a cooldown" do
        expect(checker.update_cooldown).to be_nil
      end
    end

    context "when min-release-age is explicitly 0" do
      let(:dependency_files) do
        project_dependency_files("npm6/npmrc_min_release_age").reject { |f| f.name == ".npmrc" } +
          [Dependabot::DependencyFile.new(name: ".npmrc", content: "min-release-age=0\n")]
      end

      it "does not apply a cooldown" do
        expect(checker.update_cooldown).to be_nil
      end

      context "when a dependabot.yml cooldown is also set" do
        let(:checker) do
          described_class.new(
            dependency: dependency,
            dependency_files: dependency_files,
            credentials: credentials,
            update_cooldown: Dependabot::Package::ReleaseCooldownOptions.new(default_days: 5),
            options: options
          )
        end

        it "keeps the dependabot.yml cooldown unchanged" do
          expect(checker.update_cooldown.default_days).to eq(5)
        end
      end
    end

    context "when this is a security update" do
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency.name,
            package_manager: "npm_and_yarn",
            vulnerable_versions: ["< 99.0.0"]
          )
        ]
      end

      it "does not apply the npmrc min-release-age cooldown floor" do
        expect(checker.update_cooldown).to be_nil
      end

      it "logs that the npmrc value is bypassed" do
        allow(Dependabot.logger).to receive(:info)

        checker

        expect(Dependabot.logger).to have_received(:info)
          .with(".npmrc min-release-age (3 days) is bypassed for this security update.")
      end
    end

    context "when an explicit update_cooldown already exceeds the npmrc floor" do
      let(:checker) do
        described_class.new(
          dependency: dependency,
          dependency_files: dependency_files,
          credentials: credentials,
          update_cooldown: Dependabot::Package::ReleaseCooldownOptions.new(default_days: 10),
          options: options
        )
      end

      it "keeps default_days unchanged and logs no warning" do
        expect(Dependabot.logger).not_to receive(:warn)
        expect(checker.update_cooldown.default_days).to eq(10)
      end

      it "logs that the dependabot.yml cooldown is used" do
        allow(Dependabot.logger).to receive(:info)

        checker

        expect(Dependabot.logger).to have_received(:info).with(
          ".npmrc min-release-age (3 days) is already satisfied by all dependabot.yml update_cooldown " \
          "values; the dependabot.yml cooldown is used."
        )
      end
    end

    context "when dependabot.yml default_days is below the npmrc floor" do
      let(:checker) do
        described_class.new(
          dependency: dependency,
          dependency_files: dependency_files,
          credentials: credentials,
          update_cooldown: Dependabot::Package::ReleaseCooldownOptions.new(default_days: 1),
          options: options
        )
      end

      it "raises default_days to the npmrc floor and logs semver-field warnings only" do
        expect(Dependabot.logger).to receive(:warn).with(
          ".npmrc min-release-age (3 days) conflicts with dependabot.yml update_cooldown " \
          "(default_days: 1); it acts as a minimum floor for all cooldown values."
        ).once
        # ReleaseCooldownOptions derives semver fields from default_days when not set
        # explicitly, so all three are 1 and each gets an override warning.
        %w(semver_major_days semver_minor_days semver_patch_days).each do |field|
          expect(Dependabot.logger).to receive(:warn).with(
            ".npmrc min-release-age (3 days) overrides dependabot.yml #{field} " \
            "(1 days) because it would cause npm install to fail."
          )
        end
        expect(checker.update_cooldown.default_days).to eq(3)
      end
    end

    context "when a semver-specific day is below the npmrc floor" do
      let(:checker) do
        described_class.new(
          dependency: dependency,
          dependency_files: dependency_files,
          credentials: credentials,
          update_cooldown: Dependabot::Package::ReleaseCooldownOptions.new(
            default_days: 10,
            semver_patch_days: 1
          ),
          options: options
        )
      end

      it "raises semver_patch_days to the npmrc floor and logs an override warning" do
        expect(Dependabot.logger).to receive(:warn).with(
          ".npmrc min-release-age (3 days) conflicts with dependabot.yml update_cooldown " \
          "(default_days: 10); it acts as a minimum floor for all cooldown values."
        )
        expect(Dependabot.logger).to receive(:warn).with(
          ".npmrc min-release-age (3 days) overrides dependabot.yml semver_patch_days " \
          "(1 days) because it would cause npm install to fail."
        )
        expect(checker.update_cooldown.semver_patch_days).to eq(3)
      end
    end

    context "when include/exclude patterns are configured alongside npmrc" do
      let(:checker) do
        described_class.new(
          dependency: dependency,
          dependency_files: dependency_files,
          credentials: credentials,
          update_cooldown: Dependabot::Package::ReleaseCooldownOptions.new(
            default_days: 5,
            include: %w(lodash react)
          ),
          options: options
        )
      end

      it "drops include/exclude and logs a warning" do
        expect(Dependabot.logger).to receive(:warn).with(
          ".npmrc min-release-age does not support include/exclude patterns; " \
          "dropping dependabot.yml update_cooldown include/exclude configuration."
        )
        expect(checker.update_cooldown.include).to be_empty
        expect(checker.update_cooldown.exclude).to be_empty
        expect(checker.update_cooldown.default_days).to eq(5)
      end
    end
  end
end
