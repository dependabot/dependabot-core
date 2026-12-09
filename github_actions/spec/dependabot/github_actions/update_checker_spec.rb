# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/credential"
require "dependabot/dependency"
require "dependabot/github_actions/update_checker"
require "dependabot/github_actions/metadata_finder"
require "dependabot/github_actions/requirement"
require_common_spec "update_checkers/shared_examples_for_update_checkers"

RSpec.describe Dependabot::GithubActions::UpdateChecker do
  extend T::Sig

  sig { returns(T::Array[Dependabot::Credential]) }
  let(:credentials) { github_credentials.map { |credential| Dependabot::Credential.new(credential) } }

  let(:upload_pack_fixture) { "setup-node" }
  let(:git_commit_checker) do
    Dependabot::GitCommitChecker.new(
      dependency: dependency,
      credentials: credentials,
      ignored_versions: ignored_versions,
      raise_on_ignored: raise_on_ignored
    )
  end
  let(:service_pack_url) do
    "https://github.com/#{dependency_name}.git/info/refs" \
      "?service=git-upload-pack"
  end
  let(:reference) { "master" }
  let(:dependency_source) do
    {
      type: "git",
      url: "https://github.com/#{dependency_name}",
      ref: reference,
      branch: nil
    }
  end
  let(:dependency_version) do
    return unless Dependabot::GithubActions::Version.correct?(reference)

    Dependabot::GithubActions::Version.new(reference).to_s
  end
  let(:dependency_name) { "actions/setup-node" }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: dependency_version,
      requirements: [{
        requirement: nil,
        groups: [],
        file: ".github/workflows/workflow.yml",
        source: dependency_source,
        metadata: { declaration_string: "#{dependency_name}@master" }
      }],
      package_manager: "github_actions"
    )
  end
  let(:raise_on_ignored) { false }
  let(:ignored_versions) { [] }
  let(:security_advisories) { [] }
  let(:options) { {} }
  let(:checker) do
    described_class.new(
      dependency: dependency,
      dependency_files: [],
      credentials: credentials,
      security_advisories: security_advisories,
      ignored_versions: ignored_versions,
      raise_on_ignored: raise_on_ignored,
      update_cooldown: update_cooldown,
      options: options
    )
  end
  let(:update_cooldown) { nil }

  before do
    stub_request(:get, service_pack_url)
      .to_return(
        status: 200,
        body: fixture("git", "upload_packs", upload_pack_fixture),
        headers: {
          "content-type" => "application/x-git-upload-pack-advertisement"
        }
      )
  end

  it_behaves_like "an update checker"

  shared_context "with multiple git sources" do
    let(:upload_pack_fixture) { "checkout" }
    let(:dependency_name) { "actions/checkout" }

    let(:dependency) do
      Dependabot::Dependency.new(
        name: "actions/checkout",
        version: nil,
        package_manager: "github_actions",
        requirements: [{
          requirement: nil,
          groups: [],
          file: ".github/workflows/workflow.yml",
          metadata: { declaration_string: "actions/checkout@v2.1.0" },
          source: {
            type: "git",
            url: "https://github.com/actions/checkout",
            ref: "v2.1.0",
            branch: nil
          }
        }, {
          requirement: nil,
          groups: [],
          file: ".github/workflows/workflow.yml",
          metadata: { declaration_string: "actions/checkout@master" },
          source: {
            type: "git",
            url: "https://github.com/actions/checkout",
            ref: "master",
            branch: nil
          }
        }]
      )
    end
  end

  describe "#can_update?" do
    subject(:can_update) { checker.can_update?(requirements_to_unlock: :own) }

    context "when given a dependency with a branch reference" do
      let(:reference) { "master" }

      it { is_expected.to be_falsey }
    end

    context "when a prerelease ref is newer than its floating major tag" do
      let(:dependency_name) { "actions/checkout" }
      let(:upload_pack_fixture) { "checkout" }
      let(:reference) { "v3.0.0-rc.2" }

      before do
        pack = fixture("git", "upload_packs", upload_pack_fixture)
               .gsub(%r{refs/tags/v3\.\d+\.\d+}) { |tag| tag.sub("v3.", "vX.") }
               .sub(
                 "003e8e5e7e5ab8b370d6c329ec480221332ada57f0ab refs/tags/vX.5.2",
                 "00438e5e7e5ab8b370d6c329ec480221332ada57f0ab refs/tags/v3.0.0-rc.1"
               )
        stub_request(:get, service_pack_url).to_return(
          status: 200, body: pack, headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
        )
      end

      it "does not report an update when the selected tag would downgrade the ref" do
        expect(checker.updated_requirements.first.source_string("ref")).to eq(reference)
        expect(can_update).to be(false)
      end
    end

    context "when given a dependency with a tag reference" do
      let(:reference) { "v1.0.1" }

      it { is_expected.to be_truthy }

      context "when is up-to-date" do
        let(:reference) { "v1.1.0" }

        it { is_expected.to be_falsey }

        context "when SHA pinning is enabled" do
          let(:options) { { github_actions_pin_to_sha: true } }

          it "creates a requirement-only update" do
            expect(checker.up_to_date?).to be(false)
            expect(can_update).to be(true)

            updated_dependency = checker.updated_dependencies(requirements_to_unlock: :own).first
            expect(updated_dependency.version).to eq("1.1.0")
            expect(updated_dependency.requirements.first.dig(:source, :ref))
              .to eq("5273d0df9c603edc4284ac8402cf650b4f1f6686")
          end
        end

        context "when SHA pinning is disabled" do
          let(:options) { { github_actions_pin_to_sha: false } }

          it { is_expected.to be_falsey }
        end
      end

      context "when it is different and up-to-date" do
        let(:upload_pack_fixture) { "checkout" }
        let(:reference) { "v3" }

        it { is_expected.to be_falsey }
      end

      context "when it is not version-like" do
        let(:upload_pack_fixture) { "reactive" }
        let(:reference) { "refassm-blog-post" }

        it { is_expected.to be_falsey }
      end

      context "when a git commit SHA pointing to the tip of a branch not named like a version" do
        let(:upload_pack_fixture) { "setup-node" }
        let(:tip_of_master) { "d963e800e3592dd31d6c76252092562d0bc7a3ba" }
        let(:reference) { tip_of_master }

        it { is_expected.to be_falsey }
      end

      context "when a git commit SHA pointing to the tip of a branch named like a version" do
        let(:upload_pack_fixture) { "run-vcpkg" }

        context "when there's a branch named like a higher version" do
          let(:tip_of_v6) { "205a4bde2b6ddf941a102fb50320ea1aa9338233" }

          let(:reference) { tip_of_v6 }

          it { is_expected.to be_truthy }
        end

        context "when there's no branch named like a higher version" do
          let(:tip_of_v10) { "34684effe7451ea95f60397e56ba34c06daced68" }

          let(:reference) { tip_of_v10 }

          it { is_expected.to be_falsey }
        end
      end

      context "when a git commit SHA pointing to the tip of a version tag" do
        let(:upload_pack_fixture) { "setup-node" }
        let(:v1_0_0_tag_sha) { "0d7d2ca66539aca4af6c5102e29a33757e2c2d2c" }
        let(:v1_1_0_tag_sha) { "5273d0df9c603edc4284ac8402cf650b4f1f6686" }

        context "when there's a higher version tag" do
          let(:reference) { v1_0_0_tag_sha }

          it { is_expected.to be_truthy }
        end

        context "when there's no higher version tag" do
          let(:reference) { v1_1_0_tag_sha }

          it { is_expected.to be_falsey }
        end
      end

      context "with a dependency that has a latest requirement and a valid version" do
        let(:dependency_name) { "actions/create-release" }
        let(:upload_pack_fixture) { "create-release" }

        let(:dependency) do
          Dependabot::Dependency.new(
            name: dependency_name,
            version: "1",
            requirements: [{
              requirement: nil,
              groups: [],
              file: ".github/workflows/workflow.yml",
              source: {
                type: "git",
                url: "https://github.com/actions/create-release",
                ref: "latest",
                branch: nil
              },
              metadata: { declaration_string: "actions/create-release@latest" }
            }, {
              requirement: nil,
              groups: [],
              file: ".github/workflows/workflow.yml",
              source: {
                type: "git",
                url: "https://github.com/actions/create-release",
                ref: "v1",
                branch: nil
              },
              metadata: { declaration_string: "actions/create-release@v1" }
            }],
            package_manager: "github_actions"
          )
        end

        it "returns the expected value" do
          expect(can_update).to be_falsey
        end
      end
    end
  end

  describe "#latest_version" do
    subject(:latest_version) { checker.latest_version }

    let(:tip_of_master) { "d963e800e3592dd31d6c76252092562d0bc7a3ba" }

    context "when given a dependency has a branch reference" do
      let(:reference) { "master" }

      it { is_expected.to eq(tip_of_master) }
    end

    context "when given a dependency has a tag reference" do
      let(:reference) { "v1.0.1" }

      it { is_expected.to eq(Dependabot::GithubActions::Version.new("1.1.0")) }

      context "when the latest version is being ignored" do
        let(:ignored_versions) { [">= 1.1.0"] }

        it { is_expected.to eq(Dependabot::GithubActions::Version.new("1.0.4")) }
      end

      context "when all versions are being ignored" do
        let(:ignored_versions) { [">= 0"] }

        it "returns current version" do
          expect(latest_version).to be_nil
        end

        context "when raise_on_ignored is enabled" do
          let(:raise_on_ignored) { true }

          it "raises an error" do
            expect { latest_version }.to raise_error(Dependabot::AllVersionsIgnored)
          end
        end
      end

      context "when the latest version being also a branch" do
        let(:upload_pack_fixture) { "msbuild" }

        it { is_expected.to eq(Dependabot::GithubActions::Version.new("1.1.3")) }
      end

      context "when it is a major-only tag of the the latest version" do
        let(:reference) { "v1" }

        it { is_expected.to eq(Dependabot::GithubActions::Version.new("v1")) }
      end

      context "when it is a major-minor tag of the the latest version" do
        let(:reference) { "v1.1" }

        it { is_expected.to eq(Dependabot::GithubActions::Version.new("v1.1")) }
      end

      context "when it is a major-minor tag of a previous version" do
        let(:reference) { "v1.0" }

        it { is_expected.to eq(Dependabot::GithubActions::Version.new("v1.1")) }
      end
    end

    context "when a dependency with a tag reference has a major version upgrade available" do
      let(:upload_pack_fixture) { "setup-node-v2" }

      context "when using the major version" do
        let(:reference) { "v1" }

        it { is_expected.to eq(Dependabot::GithubActions::Version.new("2")) }
      end

      context "when using the major minor version" do
        let(:reference) { "v1.0" }

        it { is_expected.to eq(Dependabot::GithubActions::Version.new("2.1")) }
      end

      context "when using the full version" do
        let(:reference) { "v1.0.0" }

        it { is_expected.to eq(Dependabot::GithubActions::Version.new("2.1.3")) }
      end
    end

    context "when given a repo and the latest major does not point to the latest patch" do
      let(:upload_pack_fixture) { "cache" }

      context "when pinned to patch" do
        let(:reference) { "v2.1.3" }

        it "updates to the latest patch" do
          expect(latest_version).to eq(Dependabot::GithubActions::Version.new("3.0.11"))
        end
      end

      context "when pinned to major" do
        let(:reference) { "v2" }

        it "updates to the latest major" do
          expect(latest_version).to eq(Dependabot::GithubActions::Version.new("3"))
        end
      end
    end

    context "when a dependency that uses branches to track major releases" do
      let(:upload_pack_fixture) { "run-vcpkg" }

      context "when using the major version" do
        let(:reference) { "v7" }

        it { is_expected.to eq(Dependabot::GithubActions::Version.new("10")) }
      end

      context "when using the minor version" do
        let(:reference) { "v7.0" }

        it { is_expected.to eq(Dependabot::GithubActions::Version.new("10.5")) }
      end

      context "when using a patch version" do
        let(:reference) { "v7.0.0" }

        it { is_expected.to eq(Dependabot::GithubActions::Version.new("10.5")) }
      end
    end

    context "when a dependency has a tag reference and a branch similar to the tag" do
      let(:upload_pack_fixture) { "download-artifact" }
      let(:reference) { "v2" }

      it { is_expected.to eq(Dependabot::GithubActions::Version.new("3")) }
    end

    context "when a git commit SHA pointing to the tip of a branch not named like a version" do
      let(:upload_pack_fixture) { "setup-node" }
      let(:tip_of_master) { "d963e800e3592dd31d6c76252092562d0bc7a3ba" }
      let(:reference) { tip_of_master }

      it "considers the commit itself as the latest version" do
        expect(latest_version).to eq(tip_of_master)
      end
    end

    context "when a git commit SHA pointing to the tip of a branch named like a version" do
      let(:upload_pack_fixture) { "run-vcpkg" }

      context "when a branch named like a higher version" do
        let(:tip_of_v6) { "205a4bde2b6ddf941a102fb50320ea1aa9338233" }

        let(:reference) { tip_of_v6 }

        it { is_expected.to eq(Gem::Version.new("10.5")) }
      end

      context "when no branch named like a higher version" do
        let(:tip_of_v10) { "34684effe7451ea95f60397e56ba34c06daced68" }

        let(:reference) { tip_of_v10 }

        it { is_expected.to eq(Gem::Version.new("10.5")) }
      end
    end

    context "when a git commit SHA pointing to the tip of a version tag" do
      let(:upload_pack_fixture) { "setup-node" }
      let(:v1_0_0_tag_sha) { "0d7d2ca66539aca4af6c5102e29a33757e2c2d2c" }
      let(:v1_1_0_tag_sha) { "5273d0df9c603edc4284ac8402cf650b4f1f6686" }

      context "when there's a higher version tag" do
        let(:reference) { v1_0_0_tag_sha }

        it { is_expected.to eq(Gem::Version.new("1.1.0")) }
      end

      context "when there's no higher version tag" do
        let(:reference) { v1_1_0_tag_sha }

        it { is_expected.to eq(Gem::Version.new("1.1.0")) }
      end

      context "when there's a higher version tag and one not matching the existing tag format" do
        let(:upload_pack_fixture) { "codeql" }
        let(:v2_3_6_tag_sha) { "83f0fe6c4988d98a455712a27f0255212bba9bd4" }
        let(:reference) { v2_3_6_tag_sha }

        it { is_expected.to eq(Gem::Version.new("2.3.6")) }
      end
    end

    context "when a git commit SHA pointing to the tip of a version tag with cooldown" do
      let(:upload_pack_fixture) { "setup-node" }
      let(:v1_0_1_tag) { "v1.0.1" }

      context "when there's a higher version tag with cooldown disabled" do
        let(:reference) { v1_0_1_tag }

        it { is_expected.to eq(Gem::Version.new("1.1.0")) }
      end

      context "when there's a higher version tag with cooldown enabled" do
        let(:reference) { v1_0_1_tag }
        let(:update_cooldown) do
          Dependabot::Package::ReleaseCooldownOptions.new(default_days: 90)
        end

        before do
          allow(Time).to receive(:now).and_return(Time.parse("2019-08-06 18:29:44 -0400"))

          # Mock GitCommitChecker to return tag data for cooldown_filter
          allow(Dependabot::GitCommitChecker).to receive(:new).and_wrap_original do |method, **kwargs|
            instance = method.call(**kwargs)

            allow(instance).to receive_messages(
              refs_for_tag_with_detail: [
                Dependabot::GitTagWithDetail.new(tag: "v1.0.1", release_date: "2019-01-01T00:00:00+00:00"),
                Dependabot::GitTagWithDetail.new(tag: "v1.1.0", release_date: "2019-07-20T00:00:00+00:00")
              ],
              local_tags_for_allowed_versions: [
                Dependabot::GitTagDetails.new(tag: "v1.0.1", version: Dependabot::GithubActions::Version.new("1.0.1")),
                Dependabot::GitTagDetails.new(tag: "v1.1.0", version: Dependabot::GithubActions::Version.new("1.1.0"))
              ]
            )
            instance
          end
        end

        it { is_expected.to eq(Gem::Version.new("1.0.1")) }
      end
    end

    context "when using a dependency with multiple git refs" do
      include_context "with multiple git sources"

      it "returns the expected value" do
        expect(latest_version).to eq(Gem::Version.new("3.5.2"))
      end
    end

    context "when dealing with a realworld repository" do
      let(:upload_pack_fixture) { "github-action-push-to-another-repository" }
      let(:dependency_name) { "dependabot-fixtures/github-action-push-to-another-repository" }
      let(:dependency_version) { nil }

      let(:latest_commit_in_main) { "9e487f29582587eeb4837c0552c886bb0644b6b9" }
      let(:latest_commit_in_devel) { "c7563454dd4fbe0ea69095188860a62a19658a04" }

      before do
        allow(Time).to receive(:now).and_return(Time.parse("2022-09-07 23:33:35 +0100"))
      end

      context "when pinned to an up to date commit in the default branch" do
        let(:reference) { latest_commit_in_main }

        it "returns the expected value" do
          expect(latest_version).to eq(latest_commit_in_main)
        end
      end

      context "when pinned to an up to date commit in the default branch with cooldown enabled" do
        let(:reference) { latest_commit_in_main }
        let(:update_cooldown) do
          Dependabot::Package::ReleaseCooldownOptions.new(default_days: 90)
        end

        before do
          # Stub commit_metadata_details to return a date outside cooldown
          finder = checker.send(:latest_version_finder)
          allow(finder).to receive(:commit_metadata_details).and_return("2022-06-01T00:00:00+00:00")
        end

        it "returns the expected value" do
          expect(latest_version).to eq(latest_commit_in_main)
        end
      end

      context "when pinned to an out of date commit in the default branch" do
        let(:reference) { "f4b9c90516ad3bdcfdc6f4fcf8ba937d0bd40465" }

        it "returns the expected value" do
          expect(latest_version).to eq(latest_commit_in_main)
        end
      end

      context "when pinned to an out of date commit in the default branch with cooldown enabled" do
        let(:reference) { "f4b9c90516ad3bdcfdc6f4fcf8ba937d0bd40465" }
        let(:update_cooldown) do
          Dependabot::Package::ReleaseCooldownOptions.new(default_days: 90)
        end

        before do
          # Stub commit_metadata_details to return a recent date (within cooldown)
          finder = checker.send(:latest_version_finder)
          allow(finder).to receive(:commit_metadata_details).and_return("2022-09-05T00:00:00+00:00")
        end

        it "returns the current version" do
          expect(latest_version).to eq("f4b9c90516ad3bdcfdc6f4fcf8ba937d0bd40465")
        end
      end

      context "when pinned to an up to date commit in a non default branch" do
        let(:reference) { latest_commit_in_devel }

        it "returns the expected value" do
          expect(latest_version).to eq(latest_commit_in_devel)
        end
      end

      context "when pinned to an up to date commit in a non default branch with cooldown enabled" do
        let(:reference) { latest_commit_in_devel }
        let(:update_cooldown) do
          Dependabot::Package::ReleaseCooldownOptions.new(default_days: 90)
        end

        before do
          # Stub commit_metadata_details to return a date outside cooldown
          finder = checker.send(:latest_version_finder)
          allow(finder).to receive(:commit_metadata_details).and_return("2022-06-01T00:00:00+00:00")
        end

        it "returns the expected value" do
          expect(latest_version).to eq(latest_commit_in_devel)
        end
      end

      context "when pinned to an out of date commit in a non default branch" do
        let(:reference) { "96e7dec17bbeed08477b9edab6c3a573614b829d" }

        it "returns the expected value" do
          expect(latest_version).to eq(latest_commit_in_devel)
        end
      end

      context "when pinned to an out of date commit in a non default branch with cooldown enabled" do
        let(:reference) { "96e7dec17bbeed08477b9edab6c3a573614b829d" }
        let(:update_cooldown) do
          Dependabot::Package::ReleaseCooldownOptions.new(default_days: 90)
        end

        before do
          # Stub commit_metadata_details to return a recent date (within cooldown)
          finder = checker.send(:latest_version_finder)
          allow(finder).to receive(:commit_metadata_details).and_return("2022-09-05T00:00:00+00:00")
        end

        it "returns the expected value" do
          expect(latest_version).to eq("96e7dec17bbeed08477b9edab6c3a573614b829d")
        end
      end
    end

    context "when a git commit SHA not pointing to the tip of a branch" do
      let(:reference) { "1c24df3" }

      before do
        checker.instance_variable_set(:@git_commit_checker, git_commit_checker)
        allow(git_commit_checker).to receive_messages(
          branch_or_ref_in_release?: false,
          head_commit_for_current_branch: reference
        )

        allow(Dir).to receive(:chdir).and_yield

        allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
          .with(%r{git clone --no-checkout --filter=tree:0 --no-recurse-submodules https://github\.com/actions/setup-node},
                any_args)
          .and_return("")
      end

      context "when it's in the current (default) branch" do
        before do
          allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
            .with("git branch --remotes --contains #{reference}",
                  any_args)
            .and_return("  origin/HEAD -> origin/master\n  origin/master")
        end

        it "can update to the latest version" do
          expect(latest_version).to eq(tip_of_master)
        end
      end

      context "when it's on a different branch" do
        let(:tip_of_releases_v1) { "5273d0df9c603edc4284ac8402cf650b4f1f6686" }

        before do
          allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
            .with("git branch --remotes --contains #{reference}",
                  any_args)
            .and_return("  origin/releases/v1\n")
        end

        it "can update to the latest version" do
          expect(latest_version).to eq(tip_of_releases_v1)
        end
      end

      context "when multiple branches include it and the current (default) branch among them" do
        before do
          allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
            .with("git branch --remotes --contains #{reference}",
                  any_args)
            .and_return("  origin/HEAD -> origin/master\n  origin/master\n  origin/v1.1\n")
        end

        it "can update to the latest version" do
          expect(latest_version).to eq(tip_of_master)
        end
      end

      context "when multiple branches include it and the current (default) branch NOT among them" do
        before do
          allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
            .with("git branch --remotes --contains #{reference}",
                  any_args)
            .and_return("  origin/3.3-stable\n  origin/production\n")
        end

        it "raises an error" do
          expect { latest_version }
            .to raise_error("Multiple ambiguous branches (3.3-stable, production) include #{reference}!")
        end
      end

      context "when the pinned SHA is missing from the cloned repository" do
        before do
          allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
            .with("git branch --remotes --contains #{reference}",
                  any_args)
            .and_raise(
              Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                message: "error: no such commit #{reference}\n",
                error_context: {}
              )
            )
        end

        it "does not fail the update job" do
          expect { latest_version }.not_to raise_error
          expect(latest_version).to be_nil
        end
      end

      context "when the containing-branch lookup fails for an unexpected reason" do
        before do
          allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
            .with("git branch --remotes --contains #{reference}",
                  any_args)
            .and_raise(
              Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                message: "fatal: not a git repository\n",
                error_context: {}
              )
            )
        end

        it "re-raises the error" do
          expect { latest_version }
            .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed)
        end
      end
    end
  end

  describe "#latest_resolvable_version" do
    subject { checker.latest_resolvable_version }

    before { allow(checker).to receive(:latest_version).and_return("delegate") }

    it { is_expected.to eq("delegate") }
  end

  describe "#lowest_security_fix_version" do
    subject(:lowest_security_fix_version) { checker.lowest_security_fix_version }

    let(:upload_pack_fixture) { "ghas-to-csv" }

    let(:dependency_version) { "0.4.0" }
    let(:dependency_name) { "some-natalie/ghas-to-csv" }

    let(:security_advisories) do
      [
        Dependabot::SecurityAdvisory.new(
          dependency_name: dependency_name,
          package_manager: "github_actions",
          vulnerable_versions: [Dependabot::GithubActions::Requirement.new("< 1.0")]
        )
      ]
    end

    context "when a supported newer version is available" do
      it "updates to the least new supported version" do
        expect(lowest_security_fix_version).to eq(Dependabot::GithubActions::Version.new("1.0.0"))
      end
    end

    context "with ignored versions" do
      let(:ignored_versions) { ["= 1.0.0"] }

      it "doesn't return ignored versions" do
        expect(lowest_security_fix_version).to eq(Dependabot::GithubActions::Version.new("2.0.0"))
      end
    end

    context "when there are non vulnerable versions lower than the current version" do
      let(:upload_pack_fixture) { "ghas-to-csv" }
      let(:dependency_version) { "1.0" }

      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "github_actions",
            vulnerable_versions: [
              Dependabot::GithubActions::Requirement.new("< 0.4"),
              Dependabot::GithubActions::Requirement.new("> 1.1, < 2.0")
            ]
          )
        ]
      end

      it "still proposes an upgrade" do
        expect(lowest_security_fix_version).to eq(Dependabot::GithubActions::Version.new("2.0.0"))
      end
    end
  end

  describe "#lowest_resolvable_security_fix_version" do
    subject(:lowest_resolvable_security_fix_version) { checker.lowest_resolvable_security_fix_version }

    before do
      allow(checker)
        .to receive(:lowest_security_fix_version)
        .and_return(Dependabot::GithubActions::Version.new("2.0.0"))
    end

    it { is_expected.to eq(Dependabot::GithubActions::Version.new("2.0.0")) }
  end

  describe "#latest_commit_sha" do
    let(:source_checker) do
      instance_double(
        Dependabot::GitCommitChecker,
        local_tag_for_pinned_sha: local_tag_for_pinned_sha,
        dependency_source_details: nil
      )
    end
    let(:local_tag_for_pinned_sha) { false }
    let(:latest_version_tag) { nil }
    let(:latest_release_version) { nil }
    let(:latest_version_tag_respecting_cooldown) { nil }
    let(:version_without_release_tag) { false }
    let(:finder) do
      instance_double(
        Dependabot::GithubActions::UpdateChecker::LatestVersionFinder,
        latest_version_tag: latest_version_tag,
        latest_release_version: latest_release_version,
        latest_version_tag_respecting_cooldown: latest_version_tag_respecting_cooldown,
        version_without_release_tag?: version_without_release_tag
      )
    end

    before do
      allow(checker).to receive(:latest_commit_for_pinned_ref).and_return("branch-head-sha")
    end

    context "when no latest version tag is available" do
      it "returns nil instead of falling back to branch head" do
        expect(checker.send(:latest_commit_sha, source_checker, finder)).to be_nil
      end
    end

    context "when latest version tag exists and current SHA is not tag-resolvable" do
      let(:latest_version_tag) do
        Dependabot::GitTagDetails.new(tag: "v2.7.0", commit_sha: "ee0669bd1cc54295c223e0bb666b733df41de1c5")
      end
      let(:latest_release_version) { "cooldown-filtered-sha" }

      it "uses the finder latest_release_version SHA to keep updates aligned" do
        expect(checker.send(:latest_commit_sha, source_checker, finder)).to eq("cooldown-filtered-sha")
      end
    end

    context "when cooldown leaves the current numeric version and no matching tag" do
      let(:latest_version_tag) do
        Dependabot::GitTagDetails.new(tag: "v3.0.0", commit_sha: "ee0669bd1cc54295c223e0bb666b733df41de1c5")
      end
      let(:latest_release_version) { Dependabot::GithubActions::Version.new("2.7.0") }
      let(:version_without_release_tag) { true }

      it "does not fall back to the unfiltered branch head" do
        expect(checker).not_to receive(:latest_commit_for_pinned_ref)

        expect(checker.send(:latest_commit_sha, source_checker, finder)).to be_nil
      end
    end
  end

  describe "#latest_version_finder_for" do
    it "reuses a finder for repeated refs" do
      expect(checker).to receive(:build_latest_version_finder).once.and_call_original

      first_finder = checker.send(:latest_version_finder_for, dependency_source, ref: "v1.1.0")
      second_finder = checker.send(:latest_version_finder_for, dependency_source, ref: "v1.1.0")

      expect(second_finder).to be(first_finder)
    end

    it "does not reuse a finder for a different source with the same version" do
      first_source = dependency_source.merge(ref: "v2.3.1")
      second_source = dependency_source.merge(ref: "release-2.3.1")

      first_finder = checker.send(:latest_version_finder_for, first_source, ref: "2.3.1")
      second_finder = checker.send(:latest_version_finder_for, second_source, ref: "2.3.1")

      expect(second_finder).not_to be(first_finder)
    end
  end

  describe Dependabot::GithubActions::UpdateChecker::VersionComparator do
    let(:git_metadata_fetcher) do
      Dependabot::GitMetadataFetcher.new(
        url: "https://github.com/actions/setup-node",
        credentials: credentials
      )
    end
    let(:comparator) { described_class.new(git_metadata_fetcher: git_metadata_fetcher) }
    let(:source_checker) do
      instance_double(
        Dependabot::GitCommitChecker,
        dependency_source_details: double(ref: "5273d0df"),
        pinned_ref_looks_like_commit_sha?: true
      )
    end

    it "does not reject an untagged candidate as a downgrade from an abbreviated SHA" do
      expect(
        comparator.downgrade_commit?(
          "d963e800e3592dd31d6c76252092562d0bc7a3ba",
          "v1.1.0",
          source_checker
        )
      ).to be(false)
    end

    it "still rejects a candidate with a known lower version" do
      expect(
        comparator.downgrade_commit?(
          "0d7d2ca66539aca4af6c5102e29a33757e2c2d2c",
          "v1.1.0",
          source_checker
        )
      ).to be(true)
    end

    context "when a SHA has a version tag only in another tag stream" do
      let(:current_commit) { "a" * 40 }
      let(:git_metadata_fetcher) do
        instance_double(
          Dependabot::GitMetadataFetcher,
          refs_for_upload_pack: [
            Dependabot::GitRef.new(name: "refs/tags/exec/v8.0.0", commit_sha: current_commit)
          ],
          tags_for_upload_pack: [
            Dependabot::GitRef.new(name: "exec/v8.0.0", commit_sha: current_commit)
          ]
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          ref_looks_like_commit_sha?: true
        )
      end

      it "requires a version tag in the selected release stream" do
        expect(comparator.ref_has_version_tag?(current_commit, "v3.5.2", source_checker)).to be(false)
      end
    end

    context "when the current ref is a numeric date tag" do
      let(:current_commit) { "a" * 40 }
      let(:target_commit) { "b" * 40 }
      let(:git_metadata_fetcher) do
        instance_double(
          Dependabot::GitMetadataFetcher,
          refs_for_upload_pack: [],
          tags_for_upload_pack: [
            Dependabot::GitRef.new(name: "20240101", commit_sha: current_commit),
            Dependabot::GitRef.new(name: "20250101", commit_sha: target_commit),
            Dependabot::GitRef.new(name: "v1.1.0", commit_sha: target_commit)
          ]
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          dependency_source_details: double(ref: "20240101"),
          ref_looks_like_commit_sha?: true,
          pinned_ref_looks_like_commit_sha?: false,
          pinned_ref_looks_like_version?: true,
          head_commit_for_local_branch: nil
        )
      end

      it "does not compare the date as a version when pinning to the selected release" do
        release = Dependabot::GitTagDetails.new(tag: "v1.1.0", commit_sha: target_commit)

        expect(comparator.downgrade?(release, "20240101", source_checker)).to be(false)
      end

      it "rejects an older date tag" do
        release = Dependabot::GitTagDetails.new(tag: "20240101", commit_sha: current_commit)

        expect(comparator.downgrade?(release, "20250101", source_checker)).to be(true)
      end

      it "rejects an older date tag with a tags/ prefix" do
        release = Dependabot::GitTagDetails.new(tag: "20240101", commit_sha: current_commit)

        expect(comparator.downgrade?(release, "tags/20250101", source_checker)).to be(true)
      end

      it "allows a newer date tag" do
        release = Dependabot::GitTagDetails.new(tag: "20250101", commit_sha: target_commit)

        expect(comparator.downgrade?(release, "20240101", source_checker)).to be(false)
      end

      it "allows a numeric date tag to be pinned to the selected commit" do
        finder = instance_double(
          Dependabot::GithubActions::UpdateChecker::LatestVersionFinder,
          latest_version_tag: Dependabot::GitTagDetails.new(tag: "v1.1.0")
        )

        expect(comparator.ref_update_relevance("20240101", target_commit, source_checker, finder, true))
          .to be(true)
      end
    end

    context "when a date tag is compared with a semantic-version ref" do
      let(:current_commit) { "a" * 40 }
      let(:target_commit) { "b" * 40 }
      let(:git_metadata_fetcher) do
        instance_double(
          Dependabot::GitMetadataFetcher,
          tags_for_upload_pack: [
            Dependabot::GitRef.new(name: "v20240101.0.0", commit_sha: current_commit),
            Dependabot::GitRef.new(name: "20230101", commit_sha: target_commit)
          ]
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          dependency_source_details: double(ref: "v20240101.0.0"),
          pinned_ref_looks_like_commit_sha?: false,
          pinned_ref_looks_like_version?: true
        )
      end

      it "does not compare date and semantic versions" do
        release = Dependabot::GitTagDetails.new(
          tag: "20230101",
          version: Gem::Version.new("20230101"),
          commit_sha: target_commit
        )

        expect(comparator.downgrade?(release, "v20240101.0.0", source_checker)).to be(false)
      end
    end

    context "when comparing commits associated with date tags" do
      let(:current_commit) { "a" * 40 }
      let(:target_commit) { "b" * 40 }
      let(:git_metadata_fetcher) do
        instance_double(
          Dependabot::GitMetadataFetcher,
          refs_for_upload_pack: [],
          tags_for_upload_pack: [
            Dependabot::GitRef.new(name: "20250101", commit_sha: current_commit),
            Dependabot::GitRef.new(name: "20240101", commit_sha: target_commit)
          ]
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          dependency_source_details: double(ref: current_commit),
          ref_looks_like_commit_sha?: true,
          pinned_ref_looks_like_commit_sha?: true
        )
      end

      it "rejects an older date-tagged commit" do
        expect(comparator.downgrade_commit?(target_commit, "20250101", source_checker)).to be(true)
      end

      it "does not compare a date-tagged commit against a semantic-version tag" do
        expect(comparator.downgrade_commit?(target_commit, "v1.1.0", source_checker)).to be(false)
      end
    end

    context "when a namespaced minor prerelease is compared with a version ref" do
      let(:current_commit) { "a" * 40 }
      let(:target_commit) { "b" * 40 }
      let(:git_metadata_fetcher) do
        instance_double(
          Dependabot::GitMetadataFetcher,
          tags_for_upload_pack: [
            Dependabot::GitRef.new(name: "run/v2.7.0", commit_sha: current_commit),
            Dependabot::GitRef.new(name: "run/v3.4-rc.1.2", commit_sha: target_commit)
          ]
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          dependency_source_details: double(ref: "run/v2.7.0"),
          pinned_ref_looks_like_commit_sha?: false,
          pinned_ref_looks_like_version?: true
        )
      end

      it "parses the complete prerelease instead of a trailing numeric fragment" do
        release = Dependabot::GitTagDetails.new(tag: "run/v3.4-rc.1.2", commit_sha: target_commit)

        expect(comparator.downgrade?(release, "run/v2.7.0", source_checker)).to be(false)
      end
    end

    context "when the source ref uses a tags/ prefix" do
      let(:current_commit) { "a" * 40 }
      let(:git_metadata_fetcher) do
        instance_double(
          Dependabot::GitMetadataFetcher,
          tags_for_upload_pack: [
            Dependabot::GitRef.new(name: "v3.4", commit_sha: current_commit),
            Dependabot::GitRef.new(name: "v3.4.9", commit_sha: current_commit),
            Dependabot::GitRef.new(name: "v3.4.5", commit_sha: "b" * 40)
          ]
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          dependency_source_details: double(ref: "tags/v3.4"),
          pinned_ref_looks_like_commit_sha?: false,
          pinned_ref_looks_like_version?: true,
          head_commit_for_local_branch: current_commit
        )
      end

      it "compares the floating tag with concrete versions in its tag stream" do
        release = Dependabot::GitTagDetails.new(tag: "tags/v3.4.5", commit_sha: "b" * 40)

        expect(comparator.downgrade?(release, nil, source_checker)).to be(true)
      end
    end

    context "when a floating alias has no concrete version tag on its commit" do
      let(:current_commit) { "a" * 40 }
      let(:target_commit) { "b" * 40 }
      let(:git_metadata_fetcher) do
        instance_double(
          Dependabot::GitMetadataFetcher,
          tags_for_upload_pack: [
            Dependabot::GitRef.new(name: "v3.0.5", commit_sha: current_commit),
            Dependabot::GitRef.new(name: "v3", commit_sha: target_commit)
          ]
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          dependency_source_details: double(ref: "v3.0.5"),
          pinned_ref_looks_like_commit_sha?: false,
          pinned_ref_looks_like_version?: true,
          head_commit_for_local_branch: current_commit
        )
      end

      it "does not treat the unresolved alias as a downgrade" do
        release = Dependabot::GitTagDetails.new(tag: "v3", commit_sha: target_commit)

        expect(comparator.downgrade?(release, "v3.0.5", source_checker)).to be(false)
      end

      it "does not treat an untagged commit alias as a downgrade" do
        expect(comparator.downgrade_commit?(target_commit, "v3", source_checker)).to be(false)
      end
    end

    context "when the unresolved floating alias is older than the current version" do
      let(:current_commit) { "a" * 40 }
      let(:target_commit) { "b" * 40 }
      let(:git_metadata_fetcher) do
        instance_double(
          Dependabot::GitMetadataFetcher,
          tags_for_upload_pack: [
            Dependabot::GitRef.new(name: "v3.5.2", commit_sha: current_commit),
            Dependabot::GitRef.new(name: "v2", commit_sha: target_commit)
          ]
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          dependency_source_details: double(ref: "v3.5.2"),
          pinned_ref_looks_like_commit_sha?: false,
          pinned_ref_looks_like_version?: true,
          head_commit_for_local_branch: current_commit
        )
      end

      it "rejects a release that is conclusively older" do
        release = Dependabot::GitTagDetails.new(tag: "v2", commit_sha: target_commit)

        expect(comparator.downgrade?(release, "v3.5.2", source_checker)).to be(true)
      end

      it "rejects an untagged commit alias that is conclusively older" do
        expect(comparator.downgrade_commit?(target_commit, "v2", source_checker)).to be(true)
      end
    end

    context "when a selected alias does not point to the candidate commit" do
      let(:current_commit) { "a" * 40 }
      let(:candidate_commit) { "b" * 40 }
      let(:alias_commit) { "c" * 40 }
      let(:git_metadata_fetcher) do
        instance_double(
          Dependabot::GitMetadataFetcher,
          tags_for_upload_pack: [
            Dependabot::GitRef.new(name: "release-2.3.1", commit_sha: candidate_commit),
            Dependabot::GitRef.new(name: "release-3.5.2", commit_sha: current_commit),
            Dependabot::GitRef.new(name: "release-4.0", commit_sha: alias_commit)
          ]
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          dependency_source_details: double(ref: current_commit),
          pinned_ref_looks_like_commit_sha?: true
        )
      end

      it "compares known tags on the candidate commit before applying the alias prefix" do
        expect(comparator.downgrade_commit?(candidate_commit, "release-4.0", source_checker)).to be(true)
      end
    end

    context "when a selected alias points to another commit than the candidate" do
      let(:current_commit) { "a" * 40 }
      let(:candidate_commit) { "b" * 40 }
      let(:alias_commit) { "c" * 40 }
      let(:git_metadata_fetcher) do
        instance_double(
          Dependabot::GitMetadataFetcher,
          refs_for_upload_pack: [
            Dependabot::GitRef.new(name: "refs/tags/v3.5.2", commit_sha: current_commit),
            Dependabot::GitRef.new(name: "refs/tags/v2", commit_sha: alias_commit)
          ],
          tags_for_upload_pack: [
            Dependabot::GitRef.new(name: "v3.5.2", commit_sha: current_commit),
            Dependabot::GitRef.new(name: "v2", commit_sha: alias_commit)
          ]
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          dependency_source_details: double(ref: current_commit),
          pinned_ref_looks_like_commit_sha?: true
        )
      end

      it "does not reject an untagged branch head based only on the alias prefix" do
        expect(comparator.downgrade_commit?(candidate_commit, "v2", source_checker)).to be(false)
      end
    end

    context "when an unresolved alias is compared with a prerelease current ref" do
      let(:current_commit) { "a" * 40 }
      let(:target_commit) { "b" * 40 }
      let(:git_metadata_fetcher) do
        instance_double(
          Dependabot::GitMetadataFetcher,
          tags_for_upload_pack: [
            Dependabot::GitRef.new(name: "v3-beta", commit_sha: current_commit),
            Dependabot::GitRef.new(name: "v3.1", commit_sha: target_commit)
          ]
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          dependency_source_details: double(ref: "v3-beta"),
          pinned_ref_looks_like_commit_sha?: false,
          pinned_ref_looks_like_version?: true,
          head_commit_for_local_branch: current_commit
        )
      end

      it "does not compare numeric prefix segments with prerelease text" do
        release = Dependabot::GitTagDetails.new(tag: "v3.1", commit_sha: target_commit)

        expect(comparator.downgrade?(release, "v3-beta", source_checker)).to be(false)
      end
    end

    context "when a SHA has a floating minor alias and a lower patch tag" do
      let(:current_commit) { "a" * 40 }
      let(:target_commit) { "b" * 40 }
      let(:git_metadata_fetcher) do
        instance_double(
          Dependabot::GitMetadataFetcher,
          tags_for_upload_pack: [
            Dependabot::GitRef.new(name: "v3.4", commit_sha: current_commit),
            Dependabot::GitRef.new(name: "v3.3.9", commit_sha: current_commit),
            Dependabot::GitRef.new(name: "v3.3.10", commit_sha: target_commit)
          ]
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          dependency_source_details: double(ref: current_commit),
          pinned_ref_looks_like_commit_sha?: true
        )
      end

      it "uses the full minor prefix when comparing a selected release" do
        release = Dependabot::GitTagDetails.new(tag: "v3.3.10", commit_sha: target_commit)

        expect(comparator.downgrade?(release, current_commit, source_checker)).to be(true)
      end
    end

    context "when a selected alias resolves only to a partial version" do
      let(:current_commit) { "a" * 40 }
      let(:target_commit) { "b" * 40 }
      let(:git_metadata_fetcher) do
        instance_double(
          Dependabot::GitMetadataFetcher,
          tags_for_upload_pack: [
            Dependabot::GitRef.new(name: "v3.5.2", commit_sha: current_commit),
            Dependabot::GitRef.new(name: "v3", commit_sha: target_commit),
            Dependabot::GitRef.new(name: "v3.5", commit_sha: target_commit)
          ]
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          dependency_source_details: double(ref: "v3.5.2"),
          pinned_ref_looks_like_commit_sha?: false,
          pinned_ref_looks_like_version?: true
        )
      end

      it "does not compare the partial version as a concrete release" do
        release = Dependabot::GitTagDetails.new(tag: "v3", commit_sha: target_commit)

        expect(comparator.downgrade?(release, "v3.5.2", source_checker)).to be(false)
      end

      it "does not compare a partial target commit version as a concrete release" do
        expect(comparator.downgrade_commit?(target_commit, "v3", source_checker)).to be(false)
      end

      context "when the partial version proves the target is older" do
        let(:git_metadata_fetcher) do
          instance_double(
            Dependabot::GitMetadataFetcher,
            tags_for_upload_pack: [
              Dependabot::GitRef.new(name: "v3.5.2", commit_sha: current_commit),
              Dependabot::GitRef.new(name: "v3", commit_sha: target_commit),
              Dependabot::GitRef.new(name: "v3.4", commit_sha: target_commit)
            ]
          )
        end

        it "rejects the older partial prefix" do
          release = Dependabot::GitTagDetails.new(tag: "v3", commit_sha: target_commit)

          expect(comparator.downgrade?(release, "v3.5.2", source_checker)).to be(true)
        end
      end
    end
  end

  describe "#updated_requirements" do
    subject(:updated_requirements) { checker.updated_requirements }

    context "when the selected date tag belongs to another prefix stream" do
      let(:prefix_refs) { %w(v20230101 release-20250101) }
      let(:checker_dependency_files) { [] }
      let(:selected_release) do
        Dependabot::GitTagDetails.new(
          tag: "v20240101",
          version: Dependabot::GithubActions::Version.new("v20240101"),
          commit_sha: "a" * 40
        )
      end
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "20230101",
          package_manager: "github_actions",
          requirements: prefix_refs.map do |ref|
            {
              requirement: nil,
              groups: [],
              file: ".github/workflows/workflow.yml",
              source: dependency_source.merge(ref: ref),
              metadata: { declaration_string: "#{dependency_name}@#{ref}" }
            }
          end
        )
      end
      let(:checker) do
        described_class.new(
          dependency: dependency,
          dependency_files: checker_dependency_files,
          credentials: credentials,
          security_advisories: [],
          ignored_versions: [],
          raise_on_ignored: false,
          update_cooldown: nil,
          options: options
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          git_dependency?: true,
          pinned_ref_looks_like_version?: true,
          pinned_ref_looks_like_commit_sha?: false
        )
      end
      let(:git_metadata_fetcher) do
        instance_double(
          Dependabot::GitMetadataFetcher,
          tags_for_upload_pack: %w(
            v20230101 v20240101 v20250101
            release-20230101 release-20240101 release-20250101
          ).map do |tag|
            Dependabot::GitRef.new(name: tag, commit_sha: "a" * 40)
          end
        )
      end
      let(:git_helper) do
        double(git_commit_checker: source_checker, git_commit_checker_for: source_checker)
      end
      let(:finder) do
        instance_double(
          Dependabot::GithubActions::UpdateChecker::LatestVersionFinder,
          latest_version_tag_respecting_cooldown: selected_release
        )
      end

      before do
        allow(checker).to receive_messages(
          git_helper: git_helper,
          git_metadata_fetcher: git_metadata_fetcher,
          latest_version_finder: finder,
          latest_version_finder_for: finder
        )
      end

      it "keeps a newer date ref from a different prefix stream" do
        expect(updated_requirements.map { |req| req.source_string("ref") })
          .to eq(%w(v20240101 release-20250101))
      end

      context "when the workflow is onboarded to actions.lock" do
        let(:checker_dependency_files) do
          [
            Dependabot::DependencyFile.new(
              name: ".github/workflows/workflow.yml",
              content: ""
            ),
            Dependabot::DependencyFile.new(
              name: ".github/workflows/actions.lock",
              content: <<~LOCK
                version: v0.0.2
                workflows:
                  ".github/workflows/workflow.yml":
                    - "actions/setup-node@v20230101"
                    - "actions/setup-node@release-20250101"
                dependencies: {}
              LOCK
            )
          ]
        end

        it "keeps a newer date ref from a different prefix stream" do
          expect(updated_requirements.map { |req| req.source_string("ref") })
            .to eq(%w(v20240101 release-20250101))
        end
      end
    end

    context "when the latest allowed date tag is older than another requirement" do
      let(:ignored_versions) { [">= 20250101"] }
      let(:options) { { github_actions_pin_to_sha: pin_to_sha } }
      let(:pin_to_sha) { false }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "20240101",
          package_manager: "github_actions",
          requirements: %w(20240101 20250101).map do |ref|
            {
              requirement: nil,
              groups: [],
              file: ".github/workflows/workflow.yml",
              source: dependency_source.merge(ref: ref),
              metadata: { declaration_string: "#{dependency_name}@#{ref}" }
            }
          end
        )
      end
      let(:release) do
        Dependabot::GitTagDetails.new(
          tag: "20240101",
          version: Dependabot::GithubActions::Version.new("20240101"),
          commit_sha: "a" * 40
        )
      end
      let(:finder) do
        instance_double(
          Dependabot::GithubActions::UpdateChecker::LatestVersionFinder,
          latest_version_tag_respecting_cooldown: release
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          git_dependency?: true,
          pinned_ref_looks_like_version?: true,
          pinned_ref_looks_like_commit_sha?: false
        )
      end
      let(:git_metadata_fetcher) do
        instance_double(
          Dependabot::GitMetadataFetcher,
          tags_for_upload_pack: [
            Dependabot::GitRef.new(name: "20240101", commit_sha: "a" * 40),
            Dependabot::GitRef.new(name: "20250101", commit_sha: "b" * 40)
          ]
        )
      end
      let(:git_helper) do
        double(git_commit_checker: source_checker, git_commit_checker_for: source_checker)
      end

      before do
        allow(checker).to receive_messages(
          git_helper: git_helper,
          git_metadata_fetcher: git_metadata_fetcher,
          latest_version_finder: finder
        )
      end

      it "keeps the newer date requirement instead of downgrading it" do
        expect(updated_requirements.map { |req| req.source_string("ref") })
          .to eq(%w(20240101 20250101))
      end

      context "when SHA pinning is enabled" do
        let(:pin_to_sha) { true }

        it "does not pin a newer date requirement to an older commit" do
          expect(updated_requirements.map { |req| req.source_string("ref") })
            .to eq(["a" * 40, "20250101"])
        end

        it "reports a same-version tag-to-SHA conversion as an update" do
          allow(checker).to receive(:latest_version)
            .and_return(Dependabot::GithubActions::Version.new("20240101"))
          allow(source_checker).to receive(:ref_looks_like_commit_sha?) do |ref|
            ref.match?(/\A[0-9a-f]{40}\z/)
          end

          expect(checker.up_to_date?).to be(false)
          expect(checker.can_update?(requirements_to_unlock: :own)).to be(true)
        end
      end
    end

    context "when a dependency with a branch reference" do
      let(:reference) { "master" }

      it { is_expected.to eq(dependency.requirements) }
    end

    context "with string-keyed source details" do
      let(:reference) { "v1.0.1" }
      let(:dependency_source) do
        {
          "type" => "git",
          "url" => "https://github.com/#{dependency_name}",
          "ref" => reference,
          "branch" => nil,
          "custom" => "preserved"
        }
      end

      it "preserves the source payload and key style" do
        source = updated_requirements.first.source_hash

        expect(source).to include("ref" => "v1.1.0", "custom" => "preserved")
        expect(source).not_to have_key(:ref)
      end
    end

    context "with YAML source metadata" do
      let(:reference) { "v1.0.1" }
      let(:yaml_source) do
        {
          path: ["jobs", "build", "steps", 0, "uses"],
          value: { kind: "scalar", start_line: 5, start_column: 14 },
          target: { kind: "scalar", style: "plain", start_line: 5, start_column: 14 }
        }
      end

      before do
        dependency.requirements.first[:metadata] = {
          declaration_string: "#{dependency_name}@#{reference}",
          yaml_source: yaml_source
        }
      end

      it "preserves the metadata when updating the ref" do
        expect(updated_requirements.first.metadata&.fetch(:yaml_source)).to eq(yaml_source)
      end
    end

    context "when a root composite action is fetched with an invalid workflow lockfile" do
      let(:dependency_files) do
        [
          Dependabot::DependencyFile.new(name: "action.yml", content: ""),
          Dependabot::DependencyFile.new(name: ".github/workflows/actions.lock", content: "version: [")
        ]
      end
      let(:reference) { "v1.0.1" }

      before do
        dependency.requirements.first[:file] = "action.yml"
      end

      it "updates without parsing the unrelated lockfile" do
        expect(updated_requirements.first.dig(:source, :ref)).to eq("v1.1.0")
      end
    end

    context "when the pinned SHA is missing from the cloned repository" do
      let(:reference) { "0123456789abcdef0123456789abcdef01234567" }

      before do
        allow(Dir).to receive(:chdir).and_yield

        allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
          .with(%r{git clone --no-checkout --filter=tree:0 --no-recurse-submodules https://github\.com/actions/setup-node},
                any_args)
          .and_return("")

        allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
          .with("git branch --remotes --contains #{reference}",
                any_args)
          .and_raise(
            Dependabot::SharedHelpers::HelperSubprocessFailed.new(
              message: "error: no such commit #{reference}\n",
              error_context: {}
            )
          )
      end

      it "does not fail the update job and leaves the requirement unchanged" do
        expect { updated_requirements }.not_to raise_error
        expect(updated_requirements.first.dig(:source, :ref)).to eq(reference)
      end
    end

    context "when the fallback containing-branch lookup fails unexpectedly" do
      let(:reference) { "0123456789abcdef0123456789abcdef01234567" }
      let(:unexpected_error) do
        Dependabot::SharedHelpers::HelperSubprocessFailed.new(
          message: "fatal: not a git repository\n",
          error_context: {}
        )
      end

      before do
        allow(Dir).to receive(:chdir).and_yield

        allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
          .with(%r{git clone --no-checkout --filter=tree:0 --no-recurse-submodules https://github\.com/actions/setup-node},
                any_args)
          .and_return("")

        allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
          .with("git branch --remotes --contains #{reference}",
                any_args)
          .and_invoke(
            proc { "" },
            proc { raise unexpected_error }
          )
      end

      it "re-raises the error" do
        expect { updated_requirements }.to raise_error(unexpected_error)
      end
    end

    context "when the checker's own pinned-ref clone fails" do
      let(:reference) { "0123456789abcdef0123456789abcdef01234567" }

      before do
        # A non-SHA result skips the finder's clone, so only the checker's fallback clone runs.
        allow(checker.send(:latest_version_finder)).to receive(:latest_release_version).and_return(nil)

        allow(Dependabot::CommandHelpers).to receive(:capture3_with_timeout)
          .with(array_including(%r{\Agit clone .*https://github\.com/actions/setup-node }),
                any_args)
          .and_return(
            [
              "Cloning into 'dependabot_tmp_dir/actions/setup-node'...\n" \
              "fatal: write error: No space left on device\n",
              "",
              instance_double(Process::Status, success?: false, to_s: "pid 1 exit 128")
            ]
          )
      end

      it "reports a fingerprint without the repository URL or the temporary clone path" do
        expect { updated_requirements }.to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed) do |error|
          expect(error.backtrace.join("\n"))
            .to match(/update_checker\.rb:\d+:in .*UpdateChecker#latest_commit_for_pinned_ref/)
          expect(error.sentry_context[:fingerprint])
            .to eq(["git clone --no-recurse-submodules <url> <path>"])
        end
      end
    end

    context "when a git commit SHA pointing to the tip of a branch not named like a version" do
      let(:tip_of_master) { "d963e800e3592dd31d6c76252092562d0bc7a3ba" }
      let(:reference) { tip_of_master }

      context "when the specified reference is not in the latest release" do
        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            source: {
              type: "git",
              url: "https://github.com/actions/setup-node",
              ref: tip_of_master,
              branch: nil
            },
            metadata: { declaration_string: "actions/setup-node@master" }
          }]
        end

        it { is_expected.to eq(expected_requirements) }
      end
    end

    context "when a git commit SHA pointing to the tip of a branch named like a version" do
      let(:upload_pack_fixture) { "run-vcpkg" }
      let(:tip_of_v6) { "205a4bde2b6ddf941a102fb50320ea1aa9338233" }
      let(:tip_of_v10) { "34684effe7451ea95f60397e56ba34c06daced68" }

      context "when it's not the latest version" do
        let(:reference) { tip_of_v6 }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            source: {
              type: "git",
              url: "https://github.com/actions/setup-node",
              ref: tip_of_v10,
              branch: nil
            },
            metadata: { declaration_string: "actions/setup-node@master" }
          }]
        end

        it { is_expected.to eq(expected_requirements) }
      end

      context "when it's also the latest version" do
        let(:reference) { tip_of_v6 }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            source: {
              type: "git",
              url: "https://github.com/actions/setup-node",
              ref: tip_of_v10,
              branch: nil
            },
            metadata: { declaration_string: "actions/setup-node@master" }
          }]
        end

        it { is_expected.to eq(expected_requirements) }

        context "when the latest version is being ignored" do
          let(:ignored_versions) { [">= 10"] }
          let(:tip_of_v7) { "caea17de9196f8bd343efb496b1820e7438d1f83" }
          let(:expected_requirements) do
            [{
              requirement: nil,
              groups: [],
              file: ".github/workflows/workflow.yml",
              source: {
                type: "git",
                url: "https://github.com/actions/setup-node",
                ref: tip_of_v7,
                branch: nil
              },
              metadata: { declaration_string: "actions/setup-node@master" }
            }]
          end

          it { is_expected.to eq(expected_requirements) }
        end

        context "when the previous version is a short SHA" do
          let(:reference) { "5273d0df" }
          let(:expected_requirements) do
            [{
              requirement: nil,
              groups: [],
              file: ".github/workflows/workflow.yml",
              source: {
                type: "git",
                url: "https://github.com/actions/setup-node",
                ref: "5273d0df",
                branch: nil
              },
              metadata: { declaration_string: "actions/setup-node@master" }
            }]
          end

          it { is_expected.to eq(expected_requirements) }
        end
      end
    end

    context "when a dependency has a tag reference" do
      let(:reference) { "v1.0.1" }
      let(:expected_requirements) do
        [{
          requirement: nil,
          groups: [],
          file: ".github/workflows/workflow.yml",
          source: {
            type: "git",
            url: "https://github.com/actions/setup-node",
            ref: "v1.1.0",
            branch: nil
          },
          metadata: { declaration_string: "actions/setup-node@master" }
        }]
      end

      it { is_expected.to eq(expected_requirements) }

      context "when the latest version is being ignored" do
        let(:ignored_versions) { [">= 1.1.0"] }
        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            source: {
              type: "git",
              url: "https://github.com/actions/setup-node",
              ref: "v1.0.4",
              branch: nil
            },
            metadata: { declaration_string: "actions/setup-node@master" }
          }]
        end

        it { is_expected.to eq(expected_requirements) }
      end
    end

    context "when a dependency has a vulnerable tag reference" do
      let(:upload_pack_fixture) { "ghas-to-csv" }
      let(:dependency_name) { "some-natalie/ghas-to-csv" }
      let(:reference) { "v0.4.0" }

      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "github_actions",
            vulnerable_versions: [Dependabot::GithubActions::Requirement.new("< 1.0")]
          )
        ]
      end

      let(:expected_requirements) do
        [{
          requirement: nil,
          groups: [],
          file: ".github/workflows/workflow.yml",
          source: {
            type: "git",
            url: "https://github.com/#{dependency_name}",
            ref: "v1",
            branch: nil
          },
          metadata: { declaration_string: "#{dependency_name}@master" }
        }]
      end

      it { is_expected.to eq(expected_requirements) }
    end

    context "when a vulnerable dependency has a major tag reference" do
      let(:dependency_name) { "kartverket/github-workflows" }
      let(:reference) { "v2" }

      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "github_actions",
            vulnerable_versions: [Dependabot::GithubActions::Requirement.new("< 2.7.5")]
          )
        ]
      end

      context "when the major tag has not been moved and is vulnerable" do
        context "when impossible to keep precision" do
          let(:upload_pack_fixture) { "github-workflows" }

          it "changes precision to avoid the vulnerability" do
            expect(updated_requirements.first[:source][:ref]).to eq("v2.7.5")
          end
        end

        context "when possible to keep precision" do
          let(:upload_pack_fixture) { "github-workflows-with-v3" }

          it "bumps to the lowest fixed version that keeps precision" do
            expect(updated_requirements.first[:source][:ref]).to eq("v3")
          end
        end

        context "when no matching tag with a higher version is available" do
          let(:upload_pack_fixture) { "github-workflows-no-tags" }

          it "stays on the vulnerable version" do
            expect(updated_requirements.first[:source][:ref]).to eq(reference)
          end
        end
      end
    end

    context "when a non vulnerable dependency has a major tag reference" do
      let(:dependency_name) { "hashicorp/vault-action" }
      let(:reference) { "v2" }

      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "github_actions",
            vulnerable_versions: [Dependabot::GithubActions::Requirement.new("< 2.2.0")]
          )
        ]
      end

      let(:upload_pack_fixture) { "vault-action" }

      it "stays on the current major" do
        expect(updated_requirements.first[:source][:ref]).to eq("v2")
      end
    end

    context "when a dependency with a tag reference has a major version upgrade available" do
      let(:upload_pack_fixture) { "setup-node-v2" }

      context "when using the major version" do
        let(:reference) { "v1" }
        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            source: {
              type: "git",
              url: "https://github.com/actions/setup-node",
              ref: "v2",
              branch: nil
            },
            metadata: { declaration_string: "actions/setup-node@master" }
          }]
        end

        it { is_expected.to eq(expected_requirements) }
      end

      context "when using the major minor version" do
        let(:reference) { "v1.0" }
        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            source: {
              type: "git",
              url: "https://github.com/actions/setup-node",
              ref: "v2.1",
              branch: nil
            },
            metadata: { declaration_string: "actions/setup-node@master" }
          }]
        end

        it { is_expected.to eq(expected_requirements) }
      end

      context "when using the full version" do
        let(:reference) { "v1.0.0" }
        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            source: {
              type: "git",
              url: "https://github.com/actions/setup-node",
              ref: "v2.1.3",
              branch: nil
            },
            metadata: { declaration_string: "actions/setup-node@master" }
          }]
        end

        it { is_expected.to eq(expected_requirements) }
      end
    end

    context "when the same action is referenced at mixed precision across workflows" do
      let(:dependency_name) { "actions/checkout" }
      let(:upload_pack_fixture) { "checkout" }
      let(:dependency_files) { [] }
      # The combined dependency version is the lower of the two refs (v2), exactly
      # as DependencySet#combined_version resolves it when the parser merges the two
      # `uses:` occurrences into one dependency.
      let(:dependency_version) { "2" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: dependency_version,
          requirements: [
            {
              requirement: nil,
              groups: [],
              file: ".github/workflows/major.yml",
              source: { type: "git", url: "https://github.com/#{dependency_name}", ref: "v2", branch: nil },
              metadata: { declaration_string: "#{dependency_name}@v2" }
            },
            {
              requirement: nil,
              groups: [],
              file: ".github/workflows/patch.yml",
              source: { type: "git", url: "https://github.com/#{dependency_name}", ref: "v2.3.1", branch: nil },
              metadata: { declaration_string: "#{dependency_name}@v2.3.1" }
            }
          ],
          package_manager: "github_actions"
        )
      end
      let(:checker) do
        described_class.new(
          dependency: dependency,
          dependency_files: dependency_files,
          credentials: credentials,
          security_advisories: security_advisories,
          ignored_versions: ignored_versions,
          raise_on_ignored: raise_on_ignored,
          update_cooldown: update_cooldown,
          options: options
        )
      end

      def ref_for(reqs, file)
        reqs.find { |r| r[:file] == file }[:source][:ref]
      end

      context "without a lockfile (legacy regex path)" do
        let(:dependency_files) { [] }

        it "flattens both requirements to the combined (coarsest) precision" do
          expect(ref_for(updated_requirements, ".github/workflows/major.yml")).to eq("v3")
          expect(ref_for(updated_requirements, ".github/workflows/patch.yml")).to eq("v3")
        end

        context "when the selected major tag points to a newer patch" do
          before { dependency.requirements[1][:source][:ref] = "v3.4.0" }

          it "updates the patch ref to the newer major tag" do
            expect(ref_for(updated_requirements, ".github/workflows/patch.yml")).to eq("v3")
          end

          context "when SHA pinning is enabled" do
            let(:options) { { github_actions_pin_to_sha: true } }

            it "updates the patch ref to the newer commit" do
              expect(ref_for(updated_requirements, ".github/workflows/patch.yml"))
                .to eq("8e5e7e5ab8b370d6c329ec480221332ada57f0ab")
            end
          end

          context "when the selected major tag points to an older prerelease" do
            before do
              dependency.requirements[1][:source][:ref] = "v3.0.0-rc.2"
              pack = fixture("git", "upload_packs", upload_pack_fixture).sub(
                "003e8e5e7e5ab8b370d6c329ec480221332ada57f0ab refs/tags/v3.5.2",
                "00438e5e7e5ab8b370d6c329ec480221332ada57f0ab refs/tags/v3.0.0-rc.1"
              )
              stub_request(:get, service_pack_url).to_return(
                status: 200, body: pack, headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
              )
            end

            it "does not replace the newer prerelease" do
              expect(ref_for(updated_requirements, ".github/workflows/patch.yml")).to eq("v3.0.0-rc.2")
            end
          end
        end
      end

      context "when both workflows are onboarded to the lockfile" do
        let(:lockfile) do
          Dependabot::DependencyFile.new(
            name: ".github/workflows/actions.lock",
            content: <<~LOCK
              version: v0.0.2
              workflows:
                ".github/workflows/major.yml":
                  - "actions/checkout@v2"
                ".github/workflows/patch.yml":
                  - "actions/checkout@v2.3.1"
              dependencies:
                "actions/checkout@v2":
                  ref: v2
                  commit: sha1-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
                  owner_id: 44036562
                  repo_id: 197814280
                "actions/checkout@v2.3.1":
                  ref: v2.3.1
                  commit: sha1-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
                  owner_id: 44036562
                  repo_id: 197814280
            LOCK
          )
        end
        let(:major_workflow) do
          Dependabot::DependencyFile.new(
            name: ".github/workflows/major.yml", content: ""
          )
        end
        let(:patch_workflow) do
          Dependabot::DependencyFile.new(
            name: ".github/workflows/patch.yml", content: ""
          )
        end
        let(:dependency_files) { [major_workflow, patch_workflow, lockfile] }

        it "preserves each workflow's own precision" do
          expect(ref_for(updated_requirements, ".github/workflows/major.yml")).to eq("v3")
          expect(ref_for(updated_requirements, ".github/workflows/patch.yml")).to eq("v3.5.2")
        end

        it "fetches repository tag metadata once across source refs" do
          updated_requirements

          expect(a_request(:get, service_pack_url)).to have_been_made.once
        end

        context "when SHA pinning is enabled" do
          let(:options) { { github_actions_pin_to_sha: true } }

          it "uses the selected releases' full commit SHAs" do
            expect(ref_for(updated_requirements, ".github/workflows/major.yml"))
              .to match(/\A[0-9a-f]{40}\z/)
            expect(ref_for(updated_requirements, ".github/workflows/patch.yml"))
              .to match(/\A[0-9a-f]{40}\z/)
          end
        end

        context "when the combined major ref is already current" do
          let(:dependency_version) { "3" }

          before do
            dependency.requirements[0][:source][:ref] = "v3"
            dependency.requirements[1][:source][:ref] = "v3.4.0"
          end

          it "still updates the patch-pinned workflow" do
            expect(checker.up_to_date?).to be(false)
            expect(checker.can_update?(requirements_to_unlock: :own)).to be(true)
            expect(ref_for(updated_requirements, ".github/workflows/patch.yml")).to eq("v3.5.2")
            expect(checker.updated_dependencies(requirements_to_unlock: :own).first.version).to eq("3")
          end
        end

        context "when the patch-pinned ref ends in zero" do
          before do
            dependency.requirements[1][:source][:ref] = "v3.5.0"
          end

          it "preserves its three-segment precision" do
            expect(ref_for(updated_requirements, ".github/workflows/patch.yml")).to eq("v3.5.2")
          end
        end
      end
    end

    context "when cooldown filters out the latest major for a version tag reference" do
      let(:dependency_name) { "actions/checkout" }
      let(:upload_pack_fixture) { "checkout" }
      let(:reference) { "v2" }
      let(:update_cooldown) do
        Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7)
      end

      before do
        finder = checker.send(:latest_version_finder)
        allow(finder).to receive(:select_version_tags_in_cooldown_period) do |tags_with_dates|
          tags_with_dates.filter_map do |tag|
            tag_name = tag.tag
            tag_name if tag_name.start_with?("v3")
          end
        end
      end

      it "keeps the major-only precision instead of rewriting to a full version tag" do
        expect(checker.latest_version).to eq(Dependabot::GithubActions::Version.new("2"))
        expect(updated_requirements.first.dig(:source, :ref)).to eq("v2")
      end

      context "when SHA pinning is enabled" do
        let(:options) { { github_actions_pin_to_sha: true } }

        it "pins the cooldown-selected release instead of the filtered major" do
          expect(checker.latest_version).to eq(Dependabot::GithubActions::Version.new("2"))
          expect(updated_requirements.first.dig(:source, :ref))
            .to eq("ee0669bd1cc54295c223e0bb666b733df41de1c5")
        end
      end
    end

    context "when cooldown filters out the latest major for a tag-resolvable SHA reference" do
      let(:dependency_name) { "actions/checkout" }
      let(:upload_pack_fixture) { "checkout" }
      let(:reference) { "8f4b7f84864484a7bf31766abe9204da3cbe65b3" }
      let(:update_cooldown) do
        Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7)
      end

      before do
        finder = checker.send(:latest_version_finder)
        allow(finder).to receive(:select_version_tags_in_cooldown_period) do |tags_with_dates|
          tags_with_dates.filter_map do |tag|
            tag_name = tag.tag
            tag_name if tag_name.start_with?("v3")
          end
        end
      end

      it "keeps the SHA when the cooled-down tag would be a downgrade" do
        expect(checker.latest_version).to eq(Dependabot::GithubActions::Version.new("2.7.0"))
        expect(updated_requirements.first.dig(:source, :ref)).to eq(reference)
      end
    end

    context "with multiple requirement sources" do
      include_context "with multiple git sources"

      let(:expected_requirements) do
        [{
          requirement: nil,
          groups: [],
          file: ".github/workflows/workflow.yml",
          metadata: { declaration_string: "actions/checkout@v2.1.0" },
          source: {
            type: "git",
            url: "https://github.com/actions/checkout",
            ref: "v3.5.2",
            branch: nil
          }
        }, {
          requirement: nil,
          groups: [],
          file: ".github/workflows/workflow.yml",
          metadata: { declaration_string: "actions/checkout@master" },
          source: {
            type: "git",
            url: "https://github.com/actions/checkout",
            ref: "master",
            branch: nil
          }
        }]
      end

      it "returns the expected value" do
        expect(updated_requirements).to eq(expected_requirements)
      end
    end

    context "with multiple requirement sources pinned to different versions" do
      let(:dependency_name) { "actions/checkout" }
      let(:upload_pack_fixture) { "checkout" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "actions/checkout",
          version: "2",
          package_manager: "github_actions",
          requirements: [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/bump-datadog-ci.yml",
            metadata: { declaration_string: "actions/checkout@v3" },
            source: {
              type: "git",
              url: "https://github.com/actions/checkout",
              ref: "v3",
              branch: nil
            }
          }, {
            requirement: nil,
            groups: [],
            file: ".github/workflows/check-license.yml",
            metadata: { declaration_string: "actions/checkout@v2" },
            source: {
              type: "git",
              url: "https://github.com/actions/checkout",
              ref: "v2",
              branch: nil
            }
          }]
        )
      end

      let(:expected_requirements) do
        [{
          requirement: nil,
          groups: [],
          file: ".github/workflows/bump-datadog-ci.yml",
          metadata: { declaration_string: "actions/checkout@v3" },
          source: {
            type: "git",
            url: "https://github.com/actions/checkout",
            ref: "v3",
            branch: nil
          }
        }, {
          requirement: nil,
          groups: [],
          file: ".github/workflows/check-license.yml",
          metadata: { declaration_string: "actions/checkout@v2" },
          source: {
            type: "git",
            url: "https://github.com/actions/checkout",
            ref: "v3",
            branch: nil
          }
        }]
      end

      it "updates all source refs to the target ref" do
        expect(updated_requirements).to eq(expected_requirements)
      end

      context "when abbreviated SHAs refer to release-prefixed version tags" do
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "actions/checkout",
            version: nil,
            package_manager: "github_actions",
            requirements: [{
              requirement: nil,
              groups: [],
              file: ".github/workflows/workflow.yml",
              metadata: { declaration_string: "actions/checkout@28c7f3d2b5162b5ddd3dfd9a45aa55eaf396478b" },
              source: {
                type: "git",
                url: "https://github.com/actions/checkout",
                ref: "28c7f3d2b5162b5ddd3dfd9a45aa55eaf396478b",
                branch: nil
              }
            }, {
              requirement: nil,
              groups: [],
              file: ".github/workflows/workflow.yml",
              metadata: { declaration_string: "actions/checkout@8e5e7e5a" },
              source: {
                type: "git",
                url: "https://github.com/actions/checkout",
                ref: "8e5e7e5a",
                branch: nil
              }
            }]
          )
        end

        before do
          pack = fixture("git", "upload_packs", "checkout").gsub(
            %r{([0-9a-f]{4})([0-9a-f]{40} refs/tags/)v([0-9][^\n]*)}
          ) do
            match = T.must(Regexp.last_match)
            format("%04x", T.must(match[1]).to_i(16) + 7) + "#{match[2]}release-#{match[3]}"
          end
          stub_request(:get, service_pack_url).to_return(
            status: 200, body: pack, headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
          )
        end

        it "does not replace a newer abbreviated SHA with an older commit" do
          expect(updated_requirements.map { |req| req.dig(:source, :ref) }).to eq(
            %w(28c7f3d2b5162b5ddd3dfd9a45aa55eaf396478b 8e5e7e5a)
          )
        end
      end
    end

    context "with multiple requirement sources pinned to different SHAs" do
      let(:dependency_name) { "actions/checkout" }
      let(:upload_pack_fixture) { "checkout" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "actions/checkout",
          version: nil,
          package_manager: "github_actions",
          requirements: [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            metadata: { declaration_string: "actions/checkout@8e5e7e5ab8b370d6c329ec480221332ada57f0ab" },
            source: {
              type: "git",
              url: "https://github.com/actions/checkout",
              ref: "8e5e7e5ab8b370d6c329ec480221332ada57f0ab",
              branch: nil
            }
          }, {
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            metadata: { declaration_string: "actions/checkout@8f4b7f84864484a7bf31766abe9204da3cbe65b3" },
            source: {
              type: "git",
              url: "https://github.com/actions/checkout",
              ref: "8f4b7f84864484a7bf31766abe9204da3cbe65b3",
              branch: nil
            }
          }]
        )
      end

      let(:expected_requirements) do
        [{
          requirement: nil,
          groups: [],
          file: ".github/workflows/workflow.yml",
          metadata: { declaration_string: "actions/checkout@8e5e7e5ab8b370d6c329ec480221332ada57f0ab" },
          source: {
            type: "git",
            url: "https://github.com/actions/checkout",
            ref: "8e5e7e5ab8b370d6c329ec480221332ada57f0ab",
            branch: nil
          }
        }, {
          requirement: nil,
          groups: [],
          file: ".github/workflows/workflow.yml",
          metadata: { declaration_string: "actions/checkout@8f4b7f84864484a7bf31766abe9204da3cbe65b3" },
          source: {
            type: "git",
            url: "https://github.com/actions/checkout",
            ref: "8e5e7e5ab8b370d6c329ec480221332ada57f0ab",
            branch: nil
          }
        }]
      end

      it "updates all source refs to the target ref" do
        expect(updated_requirements).to eq(expected_requirements)
      end
    end

    context "with mixed tag and SHA requirements across files" do
      let(:dependency_name) { "actions/checkout" }
      let(:upload_pack_fixture) { "checkout" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "actions/checkout",
          version: "2",
          package_manager: "github_actions",
          requirements: [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow1.yml",
            metadata: { declaration_string: "actions/checkout@v2" },
            source: {
              type: "git",
              url: "https://github.com/actions/checkout",
              ref: "v2",
              branch: nil
            }
          }, {
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow2.yml",
            metadata: { declaration_string: "actions/checkout@8e5e7e5ab8b370d6c329ec480221332ada57f0ab" },
            source: {
              type: "git",
              url: "https://github.com/actions/checkout",
              ref: "8e5e7e5ab8b370d6c329ec480221332ada57f0ab",
              branch: nil
            }
          }, {
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow3.yml",
            metadata: { declaration_string: "actions/checkout@8f4b7f84864484a7bf31766abe9204da3cbe65b3" },
            source: {
              type: "git",
              url: "https://github.com/actions/checkout",
              ref: "8f4b7f84864484a7bf31766abe9204da3cbe65b3",
              branch: nil
            }
          }]
        )
      end

      let(:expected_requirements) do
        [{
          requirement: nil,
          groups: [],
          file: ".github/workflows/workflow1.yml",
          metadata: { declaration_string: "actions/checkout@v2" },
          source: {
            type: "git",
            url: "https://github.com/actions/checkout",
            ref: "v3",
            branch: nil
          }
        }, {
          requirement: nil,
          groups: [],
          file: ".github/workflows/workflow2.yml",
          metadata: { declaration_string: "actions/checkout@8e5e7e5ab8b370d6c329ec480221332ada57f0ab" },
          source: {
            type: "git",
            url: "https://github.com/actions/checkout",
            ref: "8e5e7e5ab8b370d6c329ec480221332ada57f0ab",
            branch: nil
          }
        }, {
          requirement: nil,
          groups: [],
          file: ".github/workflows/workflow3.yml",
          metadata: { declaration_string: "actions/checkout@8f4b7f84864484a7bf31766abe9204da3cbe65b3" },
          source: {
            type: "git",
            url: "https://github.com/actions/checkout",
            ref: "8e5e7e5ab8b370d6c329ec480221332ada57f0ab",
            branch: nil
          }
        }]
      end

      it "updates tag ref to latest version and SHA refs to latest version SHA" do
        expect(updated_requirements).to eq(expected_requirements)
      end

      context "when the newer major is ignored" do
        let(:ignored_versions) { [">= 3"] }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: dependency_name,
            version: "2.3.1",
            package_manager: "github_actions",
            requirements: [
              {
                requirement: nil, groups: [], file: ".github/workflows/workflow1.yml",
                metadata: { declaration_string: "actions/checkout@v3" },
                source: { type: "git", url: "https://github.com/actions/checkout", ref: "v3", branch: nil }
              },
              {
                requirement: nil, groups: [], file: ".github/workflows/workflow2.yml",
                metadata: { declaration_string: "actions/checkout@28c7f3d2b5162b5ddd3dfd9a45aa55eaf396478b" },
                source: {
                  type: "git", url: "https://github.com/actions/checkout",
                  ref: "28c7f3d2b5162b5ddd3dfd9a45aa55eaf396478b", branch: nil
                }
              },
              {
                requirement: nil, groups: [], file: ".github/workflows/workflow3.yml",
                metadata: { declaration_string: "actions/checkout@8e5e7e5ab8b370d6c329ec480221332ada57f0ab" },
                source: {
                  type: "git", url: "https://github.com/actions/checkout",
                  ref: "8e5e7e5ab8b370d6c329ec480221332ada57f0ab", branch: nil
                }
              }
            ]
          )
        end

        it "updates the older SHA without downgrading the newer refs" do
          expect(updated_requirements.map { |req| req.dig(:source, :ref) }).to eq(
            %w(v3 ee0669bd1cc54295c223e0bb666b733df41de1c5 8e5e7e5ab8b370d6c329ec480221332ada57f0ab)
          )
        end

        context "when the only other ref is an older SHA pin" do
          let(:ignored_versions) { [] }
          let(:dependency) do
            Dependabot::Dependency.new(
              name: dependency_name,
              version: "3",
              package_manager: "github_actions",
              requirements: [
                {
                  requirement: nil, groups: [], file: ".github/workflows/workflow1.yml",
                  metadata: { declaration_string: "actions/checkout@v3" },
                  source: { type: "git", url: "https://github.com/actions/checkout", ref: "v3", branch: nil }
                },
                {
                  requirement: nil, groups: [], file: ".github/workflows/workflow2.yml",
                  metadata: { declaration_string: "actions/checkout@28c7f3d2" },
                  source: {
                    type: "git", url: "https://github.com/actions/checkout",
                    ref: "28c7f3d2", branch: nil
                  }
                }
              ]
            )
          end

          it "reports an update when the older SHA pin advances" do
            expect(updated_requirements.last.dig(:source, :ref)).to eq("8e5e7e5ab8b370d6c329ec480221332ada57f0ab")
            expect(checker.up_to_date?).to be(false)
            expect(checker.can_update?(requirements_to_unlock: :own)).to be(true)
          end
        end

        context "when the only other ref is an untagged SHA pin" do
          let(:ignored_versions) { [] }
          let(:dependency) do
            Dependabot::Dependency.new(
              name: dependency_name,
              version: "3.5.2",
              package_manager: "github_actions",
              requirements: [
                {
                  requirement: nil, groups: [], file: ".github/workflows/workflow1.yml",
                  metadata: { declaration_string: "actions/checkout@v3" },
                  source: { type: "git", url: "https://github.com/actions/checkout", ref: "v3", branch: nil }
                },
                {
                  requirement: nil, groups: [], file: ".github/workflows/workflow2.yml",
                  metadata: { declaration_string: "actions/checkout@af5130cb8882054eda385840657dcbd1e19ab8f4" },
                  source: {
                    type: "git", url: "https://github.com/actions/checkout",
                    ref: "af5130cb8882054eda385840657dcbd1e19ab8f4", branch: nil
                  }
                }
              ]
            )
          end

          before do
            allow(checker).to receive(:latest_commit_for_pinned_ref)
              .and_return("8e5e7e5ab8b370d6c329ec480221332ada57f0ab")
          end

          it "does not report an update when the untagged pin changes" do
            expect(updated_requirements.last.dig(:source, :ref))
              .to eq("8e5e7e5ab8b370d6c329ec480221332ada57f0ab")
            expect(checker.up_to_date?).to be(true)
            expect(checker.can_update?(requirements_to_unlock: :own)).to be(false)
          end
        end

        context "when a SHA also has a lower concrete tag from another major" do
          before do
            pack = fixture("git", "upload_packs", upload_pack_fixture)
                   .sub(
                     "003e8e5e7e5ab8b370d6c329ec480221332ada57f0ab refs/tags/v3.5.2",
                     "003eee0669bd1cc54295c223e0bb666b733df41de1c5 refs/tags/v3.5.2"
                   )
                   .sub(
                     "003eee0669bd1cc54295c223e0bb666b733df41de1c5 refs/tags/v2.7.0",
                     "003eee0669bd1cc54295c223e0bb666b733df41de1c5 refs/tags/v2.8.0\n" \
                     "003e8e5e7e5ab8b370d6c329ec480221332ada57f0ab refs/tags/v2.7.0"
                   )
            stub_request(:get, service_pack_url).to_return(
              status: 200, body: pack, headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
            )
          end

          it "does not replace the SHA with a release from the older major" do
            expect(updated_requirements[2].dig(:source, :ref))
              .to eq("8e5e7e5ab8b370d6c329ec480221332ada57f0ab")
          end
        end

        context "when SHA pinning is enabled" do
          let(:options) { { github_actions_pin_to_sha: true } }

          it "does not replace the newer major tag with an older commit" do
            expect(updated_requirements.first.dig(:source, :ref)).to eq("v3")
          end
        end

        context "when an older patch in the same major is selected" do
          let(:ignored_versions) { [">= 3.4.0"] }

          it "preserves the floating tag pointing to a newer patch" do
            expect(updated_requirements.first.dig(:source, :ref)).to eq("v3")
          end

          context "when SHA pinning is enabled" do
            let(:options) { { github_actions_pin_to_sha: true } }

            it "does not replace the floating tag with an older commit" do
              expect(updated_requirements.first.dig(:source, :ref)).to eq("v3")
            end

            context "when the concrete version tag uses an uppercase V" do
              before do
                pack = fixture("git", "upload_packs", upload_pack_fixture).sub("refs/tags/v3.5.2", "refs/tags/V3.5.2")
                stub_request(:get, service_pack_url).to_return(
                  status: 200, body: pack, headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
                )
              end

              it "preserves the floating tag pointing to the newer version" do
                expect(updated_requirements.first.dig(:source, :ref)).to eq("v3")
              end
            end
          end

          context "when the newer SHA is abbreviated" do
            before { dependency.requirements[2][:source][:ref] = "8e5e7e5a" }

            it "does not downgrade the abbreviated SHA during a version update" do
              expect(updated_requirements[2].dig(:source, :ref)).to eq("8e5e7e5a")
            end
          end
        end

        context "when the newer SHA has only a bare major tag" do
          before do
            dependency.requirements[0][:source][:ref] = "v2.3.1"
            pack = fixture("git", "upload_packs", upload_pack_fixture)
                   .sub(
                     "8e5e7e5ab8b370d6c329ec480221332ada57f0ab refs/tags/v3\n",
                     "ee0669bd1cc54295c223e0bb666b733df41de1c5 refs/tags/v3\n"
                   ).sub(
                     "003e8e5e7e5ab8b370d6c329ec480221332ada57f0ab refs/tags/v3.5.2",
                     "00398e5e7e5ab8b370d6c329ec480221332ada57f0ab refs/tags/3"
                   )
            stub_request(:get, service_pack_url).to_return(
              status: 200, body: pack, headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
            )
          end

          it "does not downgrade the SHA" do
            expect(updated_requirements[2].dig(:source, :ref)).to eq("8e5e7e5ab8b370d6c329ec480221332ada57f0ab")
          end
        end

        context "when the older version is vulnerable" do
          let(:ignored_versions) { [] }
          let(:security_advisories) do
            [
              Dependabot::SecurityAdvisory.new(
                dependency_name: dependency_name,
                package_manager: "github_actions",
                vulnerable_versions: [Dependabot::GithubActions::Requirement.new("< 2.5.0")]
              )
            ]
          end

          before do
            dependency.requirements[1][:source][:ref] = "v2.3.1"
            dependency.requirements[1][:metadata][:declaration_string] = "actions/checkout@v2.3.1"
            dependency.requirements.rotate!
          end

          it "updates the vulnerable ref without downgrading the newer refs" do
            expect(updated_requirements.map { |req| req.dig(:source, :ref) }).to eq(
              %w(v2.5.0 8e5e7e5ab8b370d6c329ec480221332ada57f0ab v3)
            )
          end

          context "when another ref is a bare numeric major tag" do
            before do
              dependency.requirements[2][:source][:ref] = "3"
              pack = fixture("git", "upload_packs", upload_pack_fixture).gsub(
                %r{([0-9a-f]{4})([0-9a-f]{40} refs/tags/)v3\n}
              ) do
                match = T.must(Regexp.last_match)
                format("%04x", T.must(match[1]).to_i(16) - 1) + "#{match[2]}3\n"
              end
              stub_request(:get, service_pack_url).to_return(
                status: 200, body: pack, headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
              )
            end

            it "does not replace the non-vulnerable ref with the older security fix" do
              expect(updated_requirements[2].dig(:source, :ref)).to eq("3")
            end
          end

          context "when the newer SHA is abbreviated" do
            before { dependency.requirements[1][:source][:ref] = "8e5e7e5a" }

            it "does not downgrade the abbreviated SHA" do
              expect(updated_requirements[1].dig(:source, :ref)).to eq("8e5e7e5a")
            end

            context "when separate major ranges are vulnerable" do
              before { dependency.requirements[1][:source][:ref] = "8f4b7f84864484a7bf31766abe9204da3cbe65b3" }

              let(:security_advisories) do
                [
                  Dependabot::SecurityAdvisory.new(
                    dependency_name: dependency_name,
                    package_manager: "github_actions",
                    vulnerable_versions: [Dependabot::GithubActions::Requirement.new("< 2.5.0")]
                  ),
                  Dependabot::SecurityAdvisory.new(
                    dependency_name: dependency_name,
                    package_manager: "github_actions",
                    vulnerable_versions: [
                      Dependabot::GithubActions::Requirement.new(">= 3.0.0, < 3.5.2")
                    ]
                  )
                ]
              end

              it "selects a secure upgrade for each vulnerable ref" do
                expect(updated_requirements.map { |req| req.dig(:source, :ref) }).to eq(
                  %w(v2.5.0 v3.5.2 v3)
                )
              end
            end
          end
        end

        context "when different major tags share a commit" do
          before do
            pack = fixture("git", "upload_packs", upload_pack_fixture).sub(
              "8e5e7e5ab8b370d6c329ec480221332ada57f0ab refs/tags/v3\n",
              "ee0669bd1cc54295c223e0bb666b733df41de1c5 refs/tags/v3\n"
            )
            stub_request(:get, service_pack_url).to_return(
              status: 200, body: pack, headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
            )
          end

          it "does not downgrade the newer major tag" do
            expect(updated_requirements.first.dig(:source, :ref)).to eq("v3")
          end
        end

        context "when an exact version shares a commit with a newer major" do
          before do
            dependency.requirements[0][:source][:ref] = "v2.3.1"
            pack = fixture("git", "upload_packs", upload_pack_fixture).sub(
              "8e5e7e5ab8b370d6c329ec480221332ada57f0ab refs/tags/v3.5.2",
              "28c7f3d2b5162b5ddd3dfd9a45aa55eaf396478b refs/tags/v3.5.2"
            )
            stub_request(:get, service_pack_url).to_return(
              status: 200, body: pack, headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
            )
          end

          it "updates the exact version rather than treating it as the newer major" do
            expect(updated_requirements.first.dig(:source, :ref)).to eq("v2.7.0")
          end
        end

        context "when tags use a non-version prefix" do
          before do
            dependency.requirements[0][:source][:ref] = "release-3.5.2"
            dependency.requirements[1][:source][:ref] = "release-2.3.1"
            pack = fixture("git", "upload_packs", upload_pack_fixture).gsub(
              %r{([0-9a-f]{4})([0-9a-f]{40} refs/tags/)v([0-9][^\n]*)}
            ) do
              match = T.must(Regexp.last_match)
              format("%04x", T.must(match[1]).to_i(16) + 7) + "#{match[2]}release-#{match[3]}"
            end
            stub_request(:get, service_pack_url).to_return(
              status: 200, body: pack, headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
            )
          end

          it "does not downgrade the prefixed version tag" do
            expect(updated_requirements.first.dig(:source, :ref)).to eq("release-3.5.2")
          end
        end
      end
    end

    context "when SHA pinning is enabled" do
      let(:options) { { github_actions_pin_to_sha: true } }
      let(:upload_pack_fixture) { "checkout" }
      let(:dependency_name) { "actions/checkout" }

      context "with an exact version tag" do
        let(:reference) { "v2.1.0" }

        it "returns the selected release's full commit SHA" do
          expect(updated_requirements.first.dig(:source, :ref))
            .to eq("8e5e7e5ab8b370d6c329ec480221332ada57f0ab")
        end
      end

      context "with a floating version tag" do
        let(:reference) { "v2" }
        let(:ignored_versions) { [">= 3"] }

        it "pins the concrete release selected for the floating tag" do
          expect(updated_requirements.first.dig(:source, :ref))
            .to eq("ee0669bd1cc54295c223e0bb666b733df41de1c5")
        end
      end

      context "with a vulnerable version tag" do
        let(:upload_pack_fixture) { "ghas-to-csv" }
        let(:dependency_name) { "some-natalie/ghas-to-csv" }
        let(:reference) { "v0.4.0" }
        let(:security_advisories) do
          [
            Dependabot::SecurityAdvisory.new(
              dependency_name: dependency_name,
              package_manager: "github_actions",
              vulnerable_versions: [Dependabot::GithubActions::Requirement.new("< 1.0")]
            )
          ]
        end

        it "returns the lowest security fix's full commit SHA" do
          expect(updated_requirements.first.dig(:source, :ref))
            .to eq("d0b521928fa734513b5cd9c7d9d8e09db50e884a")
        end
      end

      context "with an existing SHA pin" do
        let(:reference) { "01aecccf739ca6ff86c0539fbc67a7a5007bbc81" }

        it "retains SHA-to-SHA update behavior" do
          expect(updated_requirements.first.dig(:source, :ref))
            .to eq("8e5e7e5ab8b370d6c329ec480221332ada57f0ab")
        end
      end
    end

    context "when a dependency has a path based tag reference with semver" do
      let(:service_pack_url) do
        "https://github.com/gopidesupavan/monorepo-actions.git/info/refs" \
          "?service=git-upload-pack"
      end
      let(:upload_pack_fixture) { "github-monorepo-path-based" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "gopidesupavan/monorepo-actions/first/run@run/v1.0.0",
          version: "1.0.0",
          requirements: [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            source: {
              type: "git",
              url: "https://github.com/gopidesupavan/monorepo-actions",
              ref: "run/v1.0.0",
              branch: nil
            },
            metadata: { declaration_string: "gopidesupavan/monorepo-actions/first/run@run/v1.0.0" }
          }],
          package_manager: "github_actions"
        )
      end
      let(:expected_requirements) do
        [{
          requirement: nil,
          groups: [],
          file: ".github/workflows/workflow.yml",
          source: {
            type: "git",
            url: "https://github.com/gopidesupavan/monorepo-actions",
            ref: "run/v3.0.0",
            branch: nil
          },
          metadata: { declaration_string: "gopidesupavan/monorepo-actions/first/run@run/v1.0.0" }
        }]
      end

      before do
        stub_request(:get, service_pack_url)
          .to_return(
            status: 200,
            body: fixture("git", "upload_packs", "github-monorepo-path-based"),
            headers: {
              "content-type" => "application/x-git-upload-pack-advertisement"
            }
          )
      end

      it { is_expected.to eq(expected_requirements) }

      context "when SHA pinning is enabled" do
        let(:options) { { github_actions_pin_to_sha: true } }

        it "keeps the path-prefixed tag so its update stream remains identifiable" do
          expect(updated_requirements.first.dig(:source, :ref)).to eq("run/v3.0.0")
        end
      end

      context "when a selected commit also has a tag from another action" do
        let(:ignored_versions) { [">= 3"] }

        before do
          dependency.requirements << Dependabot::DependencyRequirement.create(
            requirement: nil,
            groups: [],
            file: ".github/workflows/other.yml",
            source: {
              type: "git", url: "https://github.com/gopidesupavan/monorepo-actions",
              ref: "b36f6ae5b63d0907ee89b1c8b6590837698f642d", branch: nil
            },
            metadata: {
              declaration_string: "gopidesupavan/monorepo-actions/first/run@b36f6ae5b63d0907ee89b1c8b6590837698f642d"
            }
          )
          pack = fixture("git", "upload_packs", upload_pack_fixture).sub(
            "51f8534bada93eb5cf6b5636a535510818343ca5 refs/tags/exec/2.0.0",
            "bcf419ca1263a0dae0ceeef954e1b4ea5f781513 refs/tags/exec/8.0.0"
          )
          stub_request(:get, service_pack_url).to_return(
            status: 200, body: pack, headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
          )
        end

        it "does not compare the SHA against a different action's tag" do
          expect(updated_requirements.last.dig(:source, :ref)).to eq("b36f6ae5b63d0907ee89b1c8b6590837698f642d")
        end
      end
    end

    context "when a dependency has a path based tag reference without semver" do
      let(:service_pack_url) do
        "https://github.com/gopidesupavan/monorepo-actions.git/info/refs" \
          "?service=git-upload-pack"
      end
      let(:upload_pack_fixture) { "github-monorepo-path-based" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "gopidesupavan/monorepo-actions/second/exec@exec/1.0.0",
          version: "1.0.0",
          requirements: [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            source: {
              type: "git",
              url: "https://github.com/gopidesupavan/monorepo-actions",
              ref: "exec/1.0.0",
              branch: nil
            },
            metadata: { declaration_string: "gopidesupavan/monorepo-actions/second/exec@exec/1.0.0" }
          }],
          package_manager: "github_actions"
        )
      end
      let(:expected_requirements) do
        [{
          requirement: nil,
          groups: [],
          file: ".github/workflows/workflow.yml",
          source: {
            type: "git",
            url: "https://github.com/gopidesupavan/monorepo-actions",
            ref: "exec/2.0.0",
            branch: nil
          },
          metadata: { declaration_string: "gopidesupavan/monorepo-actions/second/exec@exec/1.0.0" }
        }]
      end

      before do
        stub_request(:get, service_pack_url)
          .to_return(
            status: 200,
            body: fixture("git", "upload_packs", "github-monorepo-path-based"),
            headers: {
              "content-type" => "application/x-git-upload-pack-advertisement"
            }
          )
      end

      it { is_expected.to eq(expected_requirements) }
    end
  end

  context "with a version comparator" do
    describe "#version_for_current_ref" do
      let(:commit) { "a" * 40 }
      let(:tags) do
        [
          Dependabot::GitRef.new(name: "v3", commit_sha: commit),
          Dependabot::GitRef.new(name: "v3.0", commit_sha: commit),
          Dependabot::GitRef.new(name: "v3.0.0-rc.1", commit_sha: commit)
        ]
      end
      let(:git_metadata_fetcher) { instance_double(Dependabot::GitMetadataFetcher, tags_for_upload_pack: tags) }
      let(:source_checker) do
        instance_double(Dependabot::GitCommitChecker, pinned_ref_looks_like_commit_sha?: true)
      end
      let(:comparator) do
        Dependabot::GithubActions::UpdateChecker::VersionComparator.new(git_metadata_fetcher: git_metadata_fetcher)
      end

      it "prefers the concrete prerelease over floating aliases on the same commit" do
        expect(comparator.version_for_current_ref(commit, "v2.7.0", source_checker))
          .to eq(Gem::Version.new("3.0.0-rc.1"))
      end

      context "when the matching major tag is namespaced" do
        let(:tags) { [Dependabot::GitRef.new(name: "run/v3", commit_sha: commit)] }

        it "resolves the major version within the matching tag path" do
          expect(comparator.version_for_current_ref(commit, "run/v2.0.0", source_checker))
            .to eq(Gem::Version.new("3"))
        end

        context "when it is a major prerelease" do
          let(:tags) { [Dependabot::GitRef.new(name: "run/v3-rc", commit_sha: commit)] }

          it "resolves the prerelease within the matching tag path" do
            expect(comparator.version_for_current_ref(commit, "run/v2.0.0", source_checker))
              .to eq(Gem::Version.new("3-rc"))
          end

          context "when the prerelease has a dotted identifier" do
            let(:tags) { [Dependabot::GitRef.new(name: "run/v3-rc.1", commit_sha: commit)] }

            it "resolves the prerelease within the matching tag path" do
              expect(comparator.version_for_current_ref(commit, "run/v2.0.0", source_checker))
                .to eq(Gem::Version.new("3-rc.1"))
            end

            context "when it has multiple dotted identifiers" do
              let(:tags) { [Dependabot::GitRef.new(name: "run/v3-rc.1.2", commit_sha: commit)] }

              it "resolves the complete major prerelease within the matching tag path" do
                expect(comparator.version_for_current_ref(commit, "run/v2.0.0", source_checker))
                  .to eq(Gem::Version.new("3-rc.1.2"))
              end
            end
          end

          context "when the prerelease identifier contains a hyphen" do
            let(:tags) { [Dependabot::GitRef.new(name: "run/v3-beta-1", commit_sha: commit)] }

            it "resolves the prerelease within the matching tag path" do
              expect(comparator.version_for_current_ref(commit, "run/v2.0.0", source_checker))
                .to eq(Gem::Version.new("3-beta-1"))
            end
          end
        end

        describe "#up_to_date? with changed SHA refs" do
          let(:commit) { "28c7f3d2" + ("a" * 32) }
          let(:other_commit) { "28c7f3d2" + ("b" * 32) }
          let(:ref) { "28c7f3d2" }
          let(:updated_ref) { "8e5e7e5a" + ("0" * 32) }
          let(:refs) { [Dependabot::GitRef.new(name: "refs/tags/v3.5.2", commit_sha: commit)] }
          let(:tags) { [Dependabot::GitRef.new(name: "v3.5.2", commit_sha: commit)] }
          let(:dependency) do
            Dependabot::Dependency.new(
              name: "actions/checkout",
              version: "3.5.2",
              package_manager: "github_actions",
              requirements: [{
                requirement: nil,
                groups: [],
                file: ".github/workflows/workflow.yml",
                metadata: { declaration_string: "actions/checkout@#{ref}" },
                source: { type: "git", url: "https://github.com/actions/checkout", ref: ref, branch: nil }
              }]
            )
          end
          let(:git_metadata_fetcher) do
            instance_double(
              Dependabot::GitMetadataFetcher,
              refs_for_upload_pack: refs,
              tags_for_upload_pack: tags
            )
          end
          let(:updated_requirements) do
            requirement = dependency.requirements.first
            updated_source = requirement.source_hash.merge(ref: updated_ref)
            [Dependabot::DependencyRequirement.create(requirement.merge(source: updated_source))]
          end

          before do
            allow(checker).to receive_messages(
              git_metadata_fetcher: git_metadata_fetcher,
              latest_version: Dependabot::GithubActions::Version.new("3.5.2"),
              updated_requirements: updated_requirements
            )
          end

          context "when the abbreviation matches multiple commits" do
            let(:refs) do
              [
                Dependabot::GitRef.new(name: "refs/tags/v3.5.2", commit_sha: commit),
                Dependabot::GitRef.new(name: "refs/heads/another", commit_sha: other_commit)
              ]
            end

            it "does not report an update for an ambiguous abbreviated SHA" do
              expect(checker.up_to_date?).to be(true)
            end

            context "when the abbreviation is numeric and pinning is enabled" do
              let(:ref) { "20240101" }
              let(:commit) { "20240101" + ("a" * 32) }
              let(:other_commit) { "20240101" + ("b" * 32) }
              let(:options) { { github_actions_pin_to_sha: true } }

              it "does not interpret the ambiguous SHA as a version tag" do
                expect(checker.up_to_date?).to be(true)
              end
            end
          end

          context "when an abbreviated SHA is expanded to the same commit" do
            let(:updated_ref) { commit }

            it "does not report a requirement-only update" do
              expect(checker.up_to_date?).to be(true)
            end
          end

          context "when no Git refs or tags are advertised" do
            let(:refs) { [] }
            let(:tags) { [] }

            it "does not report an update for an empty advertisement" do
              expect(checker.up_to_date?).to be(true)
            end
          end
        end
      end
    end
  end
end
