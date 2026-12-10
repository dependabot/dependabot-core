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

      context "when a combined numeric dependency has a branch head in cooldown" do
        let(:dependency_version) { "1.0.0" }
        let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 30) }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: dependency_name,
            version: dependency_version,
            package_manager: "github_actions",
            requirements: %w(master v1.0.0).map do |ref|
              {
                requirement: nil,
                groups: [],
                file: ".github/workflows/workflow.yml",
                metadata: { declaration_string: "#{dependency_name}@#{ref}" },
                source: {
                  type: "git",
                  url: "https://github.com/#{dependency_name}",
                  ref: ref,
                  branch: nil
                }
              }
            end
          )
        end

        before do
          allow(Time).to receive(:now).and_return(Time.utc(2025, 1, 31))
          allow(checker.send(:latest_version_finder)).to receive(:fetch_date_from_git)
            .and_return("2025-01-30T00:00:00Z")
        end

        it "does not compare the branch ref with the numeric dependency version" do
          expect { can_update }.not_to raise_error
          expect(checker.updated_requirements.first.source_string("ref")).to eq("master")
        end
      end
    end

    context "when given a dependency with a tag reference" do
      let(:reference) { "v1.0.1" }

      it { is_expected.to be_truthy }

      context "when a security ref change does not change the combined version" do
        let(:dependency_version) { "3" }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: dependency_name,
            version: dependency_version,
            package_manager: "github_actions",
            requirements: %w(v3 v3.6.0).map do |ref|
              {
                requirement: nil,
                groups: [],
                file: ".github/workflows/workflow.yml",
                metadata: { declaration_string: "#{dependency_name}@#{ref}" },
                source: {
                  type: "git",
                  url: "https://github.com/#{dependency_name}",
                  ref: ref,
                  branch: nil
                }
              }
            end
          )
        end
        let(:updated_requirements) do
          dependency.requirements.map do |requirement|
            source = requirement.source_hash
            ref = source.fetch(:ref) == "v3.6.0" ? "v3.7.0" : source.fetch(:ref)
            Dependabot::DependencyRequirement.create(
              requirement.merge(source: source.merge(ref: ref))
            )
          end
        end

        before do
          allow(checker).to receive_messages(
            vulnerable?: true,
            latest_version: Dependabot::GithubActions::Version.new("3"),
            lowest_security_fix_version: Dependabot::GithubActions::Version.new("3"),
            updated_requirements: updated_requirements
          )
        end

        it "allows the security update and preserves the combined version" do
          expect(checker.up_to_date?).to be(false)
          expect(can_update).to be(true)

          updated_dependency = checker.updated_dependencies(requirements_to_unlock: :own).first
          expect(updated_dependency.version.to_s).to eq("3")
          expect(updated_dependency.requirements.map { |req| req.source_string("ref") })
            .to eq(%w(v3 v3.7.0))
        end
      end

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
          # Stub the branch-head date to return an old date (outside cooldown)
          finder = checker.send(:latest_version_finder)
          allow(finder).to receive(:fetch_date_from_git)
            .with(nil, commit_sha: latest_commit_in_main)
            .and_return("2022-06-01T00:00:00+00:00")
        end

        it "returns the expected value" do
          expect(latest_version).to eq(latest_commit_in_main)
          expect(checker.send(:latest_version_finder))
            .to have_received(:fetch_date_from_git).with(nil, commit_sha: latest_commit_in_main).once
          expect(a_request(:get, service_pack_url)).to have_been_made.once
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
          # Stub the branch-head date to return a recent date (within cooldown)
          finder = checker.send(:latest_version_finder)
          allow(finder).to receive(:fetch_date_from_git)
            .with(nil, commit_sha: latest_commit_in_main)
            .and_return("2022-09-05T00:00:00+00:00")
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
          # Stub the branch-head date to return an old date (outside cooldown)
          finder = checker.send(:latest_version_finder)
          allow(finder).to receive(:fetch_date_from_git)
            .with(nil, commit_sha: latest_commit_in_devel)
            .and_return("2022-06-01T00:00:00+00:00")
        end

        it "returns the expected value" do
          expect(latest_version).to eq(latest_commit_in_devel)
          expect(checker.send(:latest_version_finder))
            .to have_received(:fetch_date_from_git).with(nil, commit_sha: latest_commit_in_devel).once
          expect(a_request(:get, service_pack_url)).to have_been_made.once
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
          # Stub the branch-head date to return a recent date (within cooldown)
          finder = checker.send(:latest_version_finder)
          allow(finder).to receive(:fetch_date_from_git)
            .with(nil, commit_sha: latest_commit_in_devel)
            .and_return("2022-09-05T00:00:00+00:00")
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

    context "when a pinned untagged SHA ends in a date-like version" do
      let(:reference) { "#{'a' * 32}20240101" }
      let(:dependency_version) { nil }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: nil,
          package_manager: "github_actions",
          requirements: [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            metadata: { declaration_string: "#{dependency_name}@#{reference}" },
            source: {
              type: "git",
              url: "https://github.com/#{dependency_name}",
              ref: reference,
              branch: nil
            }
          }]
        )
      end

      before do
        source_checker = double(
          pinned_ref_looks_like_commit_sha?: true,
          local_tag_for_pinned_sha: nil
        )
        helper = double(git_commit_checker_for: source_checker)
        allow(checker).to receive_messages(
          git_helper: helper,
          updated_requirements: dependency.requirements,
          latest_version: nil
        )
      end

      it "does not report the SHA suffix as a version" do
        expect(checker.latest_resolvable_version).to be_nil
      end
    end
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

    context "when every available release is vulnerable" do
      let(:reference) { "v0.4.0" }

      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "github_actions",
            vulnerable_versions: [Dependabot::GithubActions::Requirement.new("< 9.0.0")]
          )
        ]
      end

      it "does not report the ordinary latest release as a security fix" do
        expect(checker.vulnerable?).to be(true)
        expect(lowest_security_fix_version).to be_nil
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
      instance_double(Dependabot::GitCommitChecker, local_tag_for_pinned_sha: local_tag_for_pinned_sha)
    end
    let(:local_tag_for_pinned_sha) { false }
    let(:latest_version_tag) { nil }
    let(:latest_release_version) { nil }
    let(:finder) do
      instance_double(
        Dependabot::GithubActions::UpdateChecker::LatestVersionFinder,
        latest_version_tag: latest_version_tag,
        latest_release_version: latest_release_version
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
  end

  describe "#updated_requirements" do
    subject(:updated_requirements) { checker.updated_requirements }

    context "when untagged SHA pins track different branches" do
      let(:dependency_name) { "actions/checkout" }
      let(:upload_pack_fixture) { "checkout" }
      let(:first_ref) { "a" * 40 }
      let(:second_ref) { "b" * 40 }
      let(:first_head) { "c" * 40 }
      let(:second_head) { "d" * 40 }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: nil,
          package_manager: "github_actions",
          requirements: [first_ref, second_ref].map do |ref|
            {
              requirement: nil,
              groups: [],
              file: ".github/workflows/workflow.yml",
              metadata: { declaration_string: "#{dependency_name}@#{ref}" },
              source: { type: "git", url: "https://github.com/#{dependency_name}", ref: ref, branch: nil }
            }
          end
        )
      end

      before do
        allow(Dependabot::GitCommitChecker).to receive(:new).and_wrap_original do |method, **kwargs|
          instance = method.call(**kwargs)
          allow(instance).to receive(:head_commit_for_pinned_ref) do
            { first_ref => first_head, second_ref => second_head }.fetch(instance.dependency_source_details.ref)
          end
          instance
        end
      end

      it "updates each SHA to its own branch head" do
        expect(updated_requirements.map { |req| req.source_string("ref") }).to eq([first_head, second_head])
      end

      context "when different untagged SHAs require a branch lookup" do
        let(:clone_urls) { [] }

        before do
          allow(Dependabot::GitCommitChecker).to receive(:new).and_wrap_original do |method, **kwargs|
            instance = method.call(**kwargs)
            allow(instance).to receive(:head_commit_for_pinned_ref).and_return(nil)
            allow(instance).to receive(:head_commit_for_local_branch) do |branch|
              { "first" => first_head, "second" => second_head }.fetch(branch)
            end
            instance
          end
          allow(Dependabot::GithubActions::RepositoryCloner).to receive(:clone) do |url:, path:, **_options|
            clone_urls << url
            FileUtils.mkdir_p(path)
          end
          allow(Dependabot::GithubActions::ContainingBranchFinder).to receive(:find) do |ref|
            { first_ref => "first", second_ref => "second" }.fetch(ref)
          end
        end

        it "reuses one clone for both branch lookups" do
          expect(updated_requirements.map { |req| req.source_string("ref") }).to eq([first_head, second_head])
          expect(clone_urls).to eq(["https://github.com/actions/checkout"])
        end

        it "reuses its branch checkout between latest_version and updated_requirements" do
          checker.latest_version
          expect(updated_requirements.map { |req| req.source_string("ref") }).to eq([first_head, second_head])

          expect(clone_urls).to eq(["https://github.com/actions/checkout"])
        end

        context "when a pin already has a head commit" do
          before do
            allow(Dependabot::GitCommitChecker).to receive(:new).and_wrap_original do |method, **kwargs|
              instance = method.call(**kwargs)
              ref = instance.dependency_source_details.ref
              allow(instance).to receive(:head_commit_for_pinned_ref)
                .and_return(ref == second_ref ? second_head : nil)
              allow(instance).to receive(:head_commit_for_local_branch) do |branch|
                { "first" => first_head, "second" => second_head }.fetch(branch)
              end
              instance
            end
          end

          it "does not warm a branch lookup for that pin" do
            checker.latest_version

            expect(Dependabot::GithubActions::ContainingBranchFinder)
              .not_to have_received(:find).with(second_ref)
          end
        end

        context "when a pin already has a local tag" do
          before do
            allow(Dependabot::GitCommitChecker).to receive(:new).and_wrap_original do |method, **kwargs|
              instance = method.call(**kwargs)
              ref = instance.dependency_source_details.ref
              allow(instance).to receive_messages(
                head_commit_for_pinned_ref: nil,
                local_tag_for_pinned_sha: ref == second_ref ? "v2.0.0" : nil
              )
              allow(instance).to receive(:head_commit_for_local_branch) do |branch|
                { "first" => first_head, "second" => second_head }.fetch(branch)
              end
              instance
            end
          end

          it "does not warm a branch lookup for that pin" do
            checker.latest_version

            expect(Dependabot::GithubActions::ContainingBranchFinder)
              .not_to have_received(:find).with(second_ref)
          end
        end

        context "with a cooldown" do
          let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 30) }

          before do
            allow(Dependabot::GithubActions::UpdateChecker::LatestVersionFinder)
              .to receive(:new).and_wrap_original do |method, **kwargs|
                finder = method.call(**kwargs)
                allow(finder).to receive(:fetch_date_from_git).and_return("2020-01-01T00:00:00Z")
                finder
              end
          end

          it "shares the clone with the commit date lookups" do
            expect(updated_requirements.map { |req| req.source_string("ref") }).to eq([first_head, second_head])
            expect(clone_urls).to eq(["https://github.com/actions/checkout"])
          end
        end
      end

      context "when the SHA commit is not tagged" do
        let(:second_ref) { first_ref }
        let(:second_head) { first_head }
        let(:clone_calls) { [] }

        before do
          allow(Dependabot::GitCommitChecker).to receive(:new).and_wrap_original do |method, **kwargs|
            instance = method.call(**kwargs)
            allow(instance).to receive_messages(
              head_commit_for_pinned_ref: nil,
              head_commit_for_local_branch: first_head
            )
            instance
          end
          allow(Dependabot::GithubActions::RepositoryCloner).to receive(:clone) do |url:, path:, **_options|
            clone_calls << url
            FileUtils.mkdir_p(path)
          end
          allow(Dependabot::GithubActions::ContainingBranchFinder).to receive(:find).and_return("main")
        end

        it "looks up the branch head with one clone" do
          checker.latest_version
          checker.latest_resolvable_version
          updated_requirements

          expect(clone_calls).to contain_exactly("https://github.com/actions/checkout")
        end
      end

      context "when the branch commit date lookup fails" do
        let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 30) }

        before do
          allow(Dependabot.logger).to receive(:warn)
          allow(Dependabot::GithubActions::RepositoryCloner).to receive(:clone) do |path:, **_options|
            FileUtils.mkdir_p(path)
          end
          allow(Dependabot::GithubActions::UpdateChecker::LatestVersionFinder)
            .to receive(:new).and_wrap_original do |method, **kwargs|
              finder = method.call(**kwargs)
              allow(finder).to receive(:fetch_date_from_git).and_raise(
                Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: "git failed", error_context: {})
              )
              finder
            end
        end

        it "logs the failure and updates to the branch heads" do
          expect(updated_requirements.map { |req| req.source_string("ref") }).to eq([first_head, second_head])
          expect(Dependabot.logger).to have_received(:warn).with(/git failed/).at_least(:once)
        end
      end

      context "when duplicate pins share a branch head" do
        let(:second_ref) { first_ref }
        let(:second_head) { first_head }
        let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 30) }
        let(:looked_up_commits) { [] }
        let(:clone_urls) { [] }

        before do
          allow(Dependabot::GithubActions::RepositoryCloner).to receive(:clone) do |url:, path:, **_options|
            clone_urls << url
            FileUtils.mkdir_p(path)
          end
          allow(Dependabot::GithubActions::UpdateChecker::LatestVersionFinder)
            .to receive(:new).and_wrap_original do |method, **kwargs|
              finder = method.call(**kwargs)
              allow(finder).to receive(:fetch_date_from_git) do |_tag, commit_sha: nil, repository_path: nil|
                looked_up_commits << commit_sha if commit_sha
                unless repository_path
                  Dir.mktmpdir("github-actions-cooldown-spec") do |directory|
                    Dependabot::GithubActions::RepositoryCloner.clone(
                      url: "https://github.com/actions/checkout",
                      path: File.join(directory, "repository"),
                      bare: true
                    )
                  end
                end
                "2024-12-01T00:00:00Z"
              end
              finder
            end
        end

        it "looks up the branch commit date once across repeated updates" do
          2.times do
            expect(checker.updated_requirements.map { |req| req.source_string("ref") }).to eq([first_head, first_head])
          end
          expect(looked_up_commits).to eq([first_head])
        end

        it "reuses the branch-head cooldown lookup after latest_version" do
          checker.latest_version
          checker.updated_requirements

          expect(clone_urls).to eq(["https://github.com/actions/checkout"])
          expect(looked_up_commits).to eq([first_head])
        end
      end

      context "when distinct pins share a branch head" do
        let(:second_head) { first_head }
        let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 30) }
        let(:looked_up_commits) { [] }

        before do
          allow(Time).to receive(:now).and_return(Time.utc(2025, 1, 31))
          allow(Dependabot::GithubActions::RepositoryCloner).to receive(:clone) do |path:, **_options|
            FileUtils.mkdir_p(path)
          end
          allow(Dependabot::GithubActions::UpdateChecker::LatestVersionFinder)
            .to receive(:new).and_wrap_original do |method, **kwargs|
              finder = method.call(**kwargs)
              allow(finder).to receive(:fetch_date_from_git) do |_tag, commit_sha: nil, **_options|
                looked_up_commits << commit_sha if commit_sha
                "2025-01-30T00:00:00Z"
              end
              finder
            end
        end

        it "looks up the shared head once and keeps each ref during cooldown" do
          expect(checker.updated_requirements.map { |req| req.source_string("ref") }).to eq([first_ref, second_ref])
          expect(looked_up_commits).to eq([first_head])
        end
      end

      context "when the second branch head is in cooldown" do
        let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 30) }

        before do
          allow(Time).to receive(:now).and_return(Time.utc(2025, 1, 31))
          allow(Dependabot::GithubActions::RepositoryCloner).to receive(:clone) do |path:, **_options|
            FileUtils.mkdir_p(path)
          end
          allow(Dependabot::GithubActions::UpdateChecker::LatestVersionFinder)
            .to receive(:new).and_wrap_original do |method, **kwargs|
              finder = method.call(**kwargs)
              allow(finder).to receive(:fetch_date_from_git) do |_tag, commit_sha:, **_options|
                commit_sha == second_head ? "2025-01-30T00:00:00Z" : "2024-12-01T00:00:00Z"
              end
              finder
            end
        end

        it "retains only the SHA whose own branch head is in cooldown" do
          expect(updated_requirements.map { |req| req.source_string("ref") }).to eq([first_head, second_ref])
        end
      end

      context "when cloning the repository for a cooldown check fails" do
        let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 30) }

        before do
          allow(Dependabot::GithubActions::RepositoryCloner).to receive(:clone).and_raise("clone failed")
          allow(Dependabot.logger).to receive(:warn)
        end

        it "continues updating and logs the failed cooldown lookup" do
          expect(updated_requirements.map { |req| req.source_string("ref") }).to eq([first_head, second_head])
          expect(Dependabot.logger).to have_received(:warn).with(/clone failed/)
        end
      end

      context "when branch heads have different commit dates from the latest tag" do
        let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 30) }
        let(:git_log_commands) { [] }
        let(:clone_urls) { [] }
        let(:tag_head) { "8e5e7e5ab8b370d6c329ec480221332ada57f0ab" }

        before do
          allow(Time).to receive(:now).and_return(Time.utc(2025, 1, 31))
          allow(Dependabot::GithubActions::RepositoryCloner).to receive(:clone) do |url:, path:, **_options|
            clone_urls << url
            FileUtils.mkdir_p(path)
          end
          allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
            .and_wrap_original do |method, command, **kwargs|
            if command.start_with?("git log -1 ")
              git_log_commands << command
              dates = {
                first_head => "2024-12-01T00:00:00Z",
                second_head => "2025-01-30T00:00:00Z",
                tag_head => "2024-12-01T00:00:00Z"
              }
              dates.fetch(command.split.last)
            elsif command.start_with?("git for-each-ref ")
              "2024-12-01T00:00:00Z"
            else
              method.call(command, **kwargs)
            end
          end
        end

        it "checks the date of each resolved branch head" do
          expect(updated_requirements.map { |req| req.source_string("ref") }).to eq([first_head, second_ref])
          expect(git_log_commands).to include(end_with(first_head), end_with(second_head))
          expect(clone_urls).to eq(["https://github.com/actions/checkout"])
        end
      end
    end

    context "when the selected SHA is also tagged with an ignored version" do
      let(:reference) { "v1.0.0" }
      let(:upload_pack_fixture) { "checkout" }
      let(:dependency_name) { "actions/checkout" }
      let(:options) { { github_actions_pin_to_sha: true } }
      let(:ignored_versions) { [">= 2.9"] }

      before do
        body = fixture("git", "upload_packs", upload_pack_fixture)
               .sub(
                 /0000\z/,
                 "003edddddddddddddddddddddddddddddddddddddddd refs/tags/v2.8.0\n" \
                 "003edddddddddddddddddddddddddddddddddddddddd refs/tags/v3.8.0\n0000"
               )
        stub_request(:get, service_pack_url).to_return(
          status: 200,
          body: body,
          headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
        )
      end

      it "reports the finder-selected release instead of an ignored tag sharing its commit" do
        expect(updated_requirements.first.dig(:source, :ref)).to eq("d" * 40)
        expect(checker.latest_resolvable_version.to_s).to eq("2.8.0")
      end

      context "when the existing pin is already a SHA" do
        let(:reference) { "01aecccf739ca6ff86c0539fbc67a7a5007bbc81" }

        it "reports the finder-selected release instead of an ignored tag sharing its commit" do
          expect(updated_requirements.first.dig(:source, :ref)).to eq("d" * 40)
          expect(checker.latest_resolvable_version.to_s).to eq("2.8.0")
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
            .to match(%r{update_checker/finder_cache\.rb:\d+:in .*#latest_commit_for_pinned_ref})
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

          context "when refs with different versions share a selected SHA" do
            let(:dependency_version) { "3" }
            let(:selected_sha) { "a" * 40 }
            let(:dependency) do
              Dependabot::Dependency.new(
                name: dependency_name,
                version: dependency_version,
                package_manager: "github_actions",
                requirements: [
                  {
                    requirement: nil,
                    groups: [],
                    file: ".github/workflows/major.yml",
                    source: {
                      type: "git",
                      url: "https://github.com/#{dependency_name}",
                      ref: "v3",
                      branch: nil
                    },
                    metadata: { declaration_string: "#{dependency_name}@v3" }
                  },
                  {
                    requirement: nil,
                    groups: [],
                    file: ".github/workflows/patch.yml",
                    source: {
                      type: "git",
                      url: "https://github.com/#{dependency_name}",
                      ref: "v4.0.0",
                      branch: nil
                    },
                    metadata: { declaration_string: "#{dependency_name}@v4.0.0" }
                  }
                ]
              )
            end
            let(:tag_by_ref) do
              {
                "v3" => Dependabot::GitTagDetails.new(
                  tag: "v3.9.9",
                  version: Dependabot::GithubActions::Version.new("3.9.9"),
                  commit_sha: selected_sha
                ),
                "v4.0.0" => Dependabot::GitTagDetails.new(
                  tag: "v4.1.0",
                  version: Dependabot::GithubActions::Version.new("4.1.0"),
                  commit_sha: selected_sha
                )
              }
            end
            let(:finder_by_ref) do
              tag_by_ref.to_h do |ref, tag|
                [
                  ref,
                  instance_double(
                    Dependabot::GithubActions::UpdateChecker::LatestVersionFinder,
                    latest_version_tag_respecting_cooldown: tag
                  )
                ]
              end
            end
            let(:source_checker) do
              instance_double(
                Dependabot::GitCommitChecker,
                pinned_ref_looks_like_version?: true,
                pinned_ref_looks_like_commit_sha?: false,
                head_commit_for_local_branch: nil
              )
            end

            before do
              allow(checker).to receive(:latest_version_finder_for) do |source|
                finder_by_ref.fetch(source.fetch(:ref))
              end
              allow(checker).to receive_messages(
                onboarded_requirement?: true,
                latest_version_finder: instance_double(
                  Dependabot::GithubActions::UpdateChecker::LatestVersionFinder,
                  latest_release_version: Dependabot::GithubActions::Version.new("3.9.9")
                ),
                git_commit_checker: instance_double(Dependabot::GitCommitChecker, git_dependency?: true),
                git_helper: instance_double(
                  Dependabot::GithubActions::Helpers::Githelper,
                  git_commit_checker_for: source_checker
                ),
                git_metadata_fetcher: instance_double(Dependabot::GitMetadataFetcher, refs_for_upload_pack: [])
              )
            end

            it "reports the same combined version regardless of requirement order" do
              requirements_in_orders = [dependency.requirements, dependency.requirements.reverse]
              reported_versions = requirements_in_orders.map do |requirements|
                reordered_dependency = Dependabot::Dependency.new(
                  name: dependency.name,
                  version: dependency.version,
                  package_manager: dependency.package_manager,
                  requirements: requirements
                )
                reordered_checker = described_class.new(
                  dependency: reordered_dependency,
                  dependency_files: dependency_files,
                  credentials: credentials,
                  security_advisories: security_advisories,
                  ignored_versions: ignored_versions,
                  raise_on_ignored: raise_on_ignored,
                  update_cooldown: update_cooldown,
                  options: options
                )
                allow(reordered_checker).to receive(:latest_version_finder_for) do |source|
                  finder_by_ref.fetch(source.fetch(:ref))
                end
                allow(reordered_checker).to receive_messages(
                  onboarded_requirement?: true,
                  latest_version_finder: instance_double(
                    Dependabot::GithubActions::UpdateChecker::LatestVersionFinder,
                    latest_release_version: Dependabot::GithubActions::Version.new("3.9.9")
                  ),
                  git_commit_checker: instance_double(Dependabot::GitCommitChecker, git_dependency?: true),
                  git_helper: instance_double(
                    Dependabot::GithubActions::Helpers::Githelper,
                    git_commit_checker_for: source_checker
                  ),
                  git_metadata_fetcher: instance_double(Dependabot::GitMetadataFetcher, refs_for_upload_pack: [])
                )
                reordered_checker.latest_resolvable_version.to_s
              end

              expect(reported_versions).to eq(%w(3.9.9 3.9.9))
            end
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

      it "rewrites SHA to the cooled-down tag commit, not the uncooldowned latest tag commit" do
        expect(checker.latest_version).to eq(Dependabot::GithubActions::Version.new("2.7.0"))
        expect(updated_requirements.first.dig(:source, :ref)).to eq("ee0669bd1cc54295c223e0bb666b733df41de1c5")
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
    end

    context "when the selected release is older than a floating version ref" do
      let(:dependency_name) { "actions/checkout" }
      let(:upload_pack_fixture) { "checkout" }
      let(:ignored_versions) { [">= 3"] }
      let(:dependency_version) { "2.7.0" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: dependency_version,
          package_manager: "github_actions",
          requirements: [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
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
            file: ".github/workflows/workflow.yml",
            metadata: { declaration_string: "actions/checkout@ee0669bd1cc54295c223e0bb666b733df41de1c5" },
            source: {
              type: "git",
              url: "https://github.com/actions/checkout",
              ref: "ee0669bd1cc54295c223e0bb666b733df41de1c5",
              branch: nil
            }
          }]
        )
      end

      it "keeps the floating ref instead of downgrading it" do
        expect(updated_requirements.first.dig(:source, :ref)).to eq("v3")
      end

      it "keeps a SHA pinned to a newer release" do
        dependency.requirements.last[:source][:ref] = "8e5e7e5ab8b370d6c329ec480221332ada57f0ab"

        expect(updated_requirements.last.dig(:source, :ref))
          .to eq("8e5e7e5ab8b370d6c329ec480221332ada57f0ab")
      end

      context "when the combined version is newer than the selected release" do
        let(:dependency_version) { "3.0.0" }

        it "reports the current version when retaining the floating ref" do
          expect(updated_requirements.first.dig(:source, :ref)).to eq("v3")
          expect(checker.latest_resolvable_version).to eq(Dependabot::GithubActions::Version.new("3.0.0"))
          expect(checker.latest_resolvable_version).to be_a(Dependabot::GithubActions::Version)
        end
      end
    end

    context "when a retained floating ref resolves above a selected patch release" do
      let(:dependency_name) { "actions/checkout" }
      let(:upload_pack_fixture) { "checkout" }
      let(:ignored_versions) { [">= 1.0.9"] }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.0.1",
          package_manager: "github_actions",
          requirements: %w(v1.0.1 release-1.0).map do |ref|
            {
              requirement: nil, groups: [], file: ".github/workflows/workflow.yml",
              metadata: { declaration_string: "#{dependency_name}@#{ref}" },
              source: { type: "git", url: "https://github.com/#{dependency_name}", ref: ref, branch: nil }
            }
          end
        )
      end

      before do
        tags = { "v1.0.8" => "a" * 40, "release-1.0" => "b" * 40, "release-1.0.9" => "b" * 40 }
        packets = tags.map do |tag, sha|
          line = "#{sha} refs/tags/#{tag}\n"
          "#{format('%04x', line.bytesize + 4)}#{line}"
        end.join
        body = fixture("git", "upload_packs", upload_pack_fixture).sub(/0000\z/, "#{packets}0000")
        stub_request(:get, service_pack_url).to_return(
          status: 200, body: body, headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
        )
      end

      it "updates the older ref without downgrading the floating ref" do
        updated = checker.updated_dependencies(requirements_to_unlock: :own).first
        expect(updated.requirements.map { |req| req.source_string("ref") }).to eq(%w(v1.0.8 release-1.0))
        expect(checker.latest_resolvable_version).to eq(Dependabot::GithubActions::Version.new("1.0.8"))
      end
    end

    context "when a tagged SHA ends in a date-like sequence during a security update" do
      let(:dependency_name) { "actions/checkout" }
      let(:upload_pack_fixture) { "checkout" }
      let(:current_sha) { "abcdef0123456789abcdef012345678920240115" }
      let(:security_advisories) do
        [Dependabot::SecurityAdvisory.new(
          dependency_name: dependency_name,
          package_manager: "github_actions",
          vulnerable_versions: [Dependabot::GithubActions::Requirement.new("< 3.0.0")]
        )]
      end
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "2.8.0",
          package_manager: "github_actions",
          requirements: ["v2.8.0", current_sha].map do |ref|
            {
              requirement: nil, groups: [], file: ".github/workflows/workflow.yml",
              metadata: { declaration_string: "#{dependency_name}@#{ref}" },
              source: { type: "git", url: "https://github.com/#{dependency_name}", ref: ref, branch: nil }
            }
          end
        )
      end

      before do
        line = "#{current_sha} refs/tags/v2.8.0\n"
        body = fixture("git", "upload_packs", upload_pack_fixture)
               .sub(/0000\z/, "#{format('%04x', line.bytesize + 4)}#{line}0000")
        stub_request(:get, service_pack_url).to_return(
          status: 200, body: body, headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
        )
      end

      it "updates the tagged SHA and tag to the safe release" do
        expect(updated_requirements.map { |req| req.source_string("ref") }).to eq(%w(v3.0.0 v3.0.0))
      end
    end

    context "when a security update retains a safe floating ref" do
      let(:dependency_name) { "actions/checkout" }
      let(:upload_pack_fixture) { "checkout" }
      let(:dependency_version) { "3.1.0" }
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "github_actions",
            vulnerable_versions: [Dependabot::GithubActions::Requirement.new("< 3.2.0")]
          )
        ]
      end
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: dependency_version,
          package_manager: "github_actions",
          requirements: %w(v3.1.0 v3).map do |ref|
            {
              requirement: nil,
              groups: [],
              file: ".github/workflows/workflow.yml",
              metadata: { declaration_string: "#{dependency_name}@#{ref}" },
              source: {
                type: "git",
                url: "https://github.com/#{dependency_name}",
                ref: ref,
                branch: nil
              }
            }
          end
        )
      end

      before do
        body = fixture("git", "upload_packs", upload_pack_fixture)
               .sub(/0000\z/, "003e#{'c' * 40} refs/tags/v3.2.0\n0000")
        stub_request(:get, service_pack_url).to_return(
          status: 200,
          body: body,
          headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
        )
      end

      it "reports a safe fix version while retaining the safe floating ref" do
        updated_dependency = checker.updated_dependencies(requirements_to_unlock: :own).first

        expect(updated_dependency.requirements.map { |req| req.source_string("ref") })
          .to eq(%w(v3.2.0 v3))
        expect(updated_dependency.version.to_s).to eq("3.2.0")
        expect(security_advisories.first.fixed_by?(updated_dependency)).to be(true)
      end
    end

    context "when a security update retains a safe SHA pin" do
      let(:dependency_name) { "actions/checkout" }
      let(:upload_pack_fixture) { "checkout" }
      let(:dependency_version) { "2.1.0" }
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "github_actions",
            vulnerable_versions: [
              Dependabot::GithubActions::Requirement.new("< 2.7.0"),
              Dependabot::GithubActions::Requirement.new(">= 3.5.0, < 3.7.0")
            ]
          )
        ]
      end
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: dependency_version,
          package_manager: "github_actions",
          requirements: %w(v3.6.0 24cb9080177205b6e8c946b17badbe402adc938f).map do |ref|
            {
              requirement: nil,
              groups: [],
              file: ".github/workflows/workflow.yml",
              metadata: { declaration_string: "#{dependency_name}@#{ref}" },
              source: {
                type: "git",
                url: "https://github.com/#{dependency_name}",
                ref: ref,
                branch: nil
              }
            }
          end
        )
      end

      before do
        helper = double
        allow(helper).to receive(:git_commit_checker_for) do |source|
          sha_pin = source[:ref].match?(/\A[0-9a-f]{40}\z/i)
          double(
            git_dependency?: true,
            pinned_ref_looks_like_commit_sha?: sha_pin,
            pinned_ref_looks_like_version?: !sha_pin,
            local_tag_for_pinned_sha: sha_pin ? "v3.4.0" : nil,
            most_specific_tag_equivalent_to_pinned_ref: "v3.6.0"
          )
        end
        allow(helper).to receive(:git_commit_checker) do
          helper.git_commit_checker_for(ref: "v3.6.0")
        end
        allow(checker).to receive(:git_helper).and_return(helper)

        body = fixture("git", "upload_packs", upload_pack_fixture)
               .sub(/0000\z/, "003e#{'d' * 40} refs/tags/v3.7.0\n0000")
        stub_request(:get, service_pack_url).to_return(
          status: 200,
          body: body,
          headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
        )
      end

      it "includes the resolved version of a retained SHA in the reported fix version" do
        expect(updated_requirements.map { |req| req.dig(:source, :ref) })
          .to eq(%w(v3.7.0 24cb9080177205b6e8c946b17badbe402adc938f))
        expect(checker.lowest_security_fix_version.to_s).to eq("3.4.0")
        expect(checker.updated_dependencies(requirements_to_unlock: :own).first.version.to_s)
          .to eq("3.4.0")
      end
    end

    context "when a normal update retains a newer floating ref" do
      let(:dependency_name) { "actions/checkout" }
      let(:upload_pack_fixture) { "checkout" }
      let(:dependency_version) { "1.0.0" }
      let(:ignored_versions) { [">= 2.6.0"] }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: dependency_version,
          package_manager: "github_actions",
          requirements: %w(v1.0.0 v2).map do |ref|
            {
              requirement: nil,
              groups: [],
              file: ".github/workflows/workflow.yml",
              metadata: { declaration_string: "#{dependency_name}@#{ref}" },
              source: {
                type: "git",
                url: "https://github.com/#{dependency_name}",
                ref: ref,
                branch: nil
              }
            }
          end
        )
      end

      it "reports the combined version of the updated requirements" do
        updated_dependency = checker.updated_dependencies(requirements_to_unlock: :own).first

        expect(updated_dependency.requirements.map { |req| req.source_string("ref") })
          .to eq(%w(v2.5.0 v2))
        expect(updated_dependency.version.to_s).to eq("2")
      end
    end

    context "when a security fix would downgrade another requirement" do
      let(:dependency_name) { "actions/checkout" }
      let(:upload_pack_fixture) { "checkout" }
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "github_actions",
            vulnerable_versions: [
              Dependabot::GithubActions::Requirement.new("< 2.7.0"),
              Dependabot::GithubActions::Requirement.new(">= 3.5.2")
            ]
          )
        ]
      end
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "2.1.0",
          package_manager: "github_actions",
          requirements: %w(v2.1.0 v3.5.2).map do |ref|
            {
              requirement: nil,
              groups: [],
              file: ".github/workflows/workflow.yml",
              metadata: { declaration_string: "actions/checkout@#{ref}" },
              source: {
                type: "git",
                url: "https://github.com/actions/checkout",
                ref: ref,
                branch: nil
              }
            }
          end
        )
      end

      it "raises a mapped update error instead of downgrading the newer vulnerable ref" do
        expect { updated_requirements }.to raise_error(Dependabot::UpdateNotPossible)
      end

      it "does not report a security fix when a vulnerable ref has no non-downgrading fix" do
        expect(checker.lowest_security_fix_version).to be_nil
        expect(checker.lowest_resolvable_security_fix_version).to be_nil
      end

      it "does not raise while checking whether an unavailable security fix can update" do
        expect { checker.can_update?(requirements_to_unlock: :own) }.not_to raise_error
        expect(checker.can_update?(requirements_to_unlock: :own)).to be(false)
      end

      context "when the workflow is onboarded" do
        let(:workflow) { Dependabot::DependencyFile.new(name: ".github/workflows/workflow.yml", content: "") }
        let(:lockfile) do
          Dependabot::DependencyFile.new(
            name: ".github/workflows/actions.lock",
            content: <<~LOCK
              version: v0.0.2
              workflows:
                ".github/workflows/workflow.yml":
                  - "actions/checkout@v2.1.0"
                  - "actions/checkout@v3.5.2"
              dependencies:
                "actions/checkout@v2.1.0":
                  ref: v2.1.0
                  commit: sha1-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
                  owner_id: 44036562
                  repo_id: 197814280
                "actions/checkout@v3.5.2":
                  ref: v3.5.2
                  commit: sha1-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
                  owner_id: 44036562
                  repo_id: 197814280
            LOCK
          )
        end
        let(:checker) do
          described_class.new(
            dependency: dependency,
            dependency_files: [workflow, lockfile],
            credentials: credentials,
            security_advisories: security_advisories
          )
        end

        it "does not report a security fix while a ref remains vulnerable" do
          expect(checker.lowest_security_fix_version).to be_nil
          expect { updated_requirements }.to raise_error(Dependabot::UpdateNotPossible)
        end
      end

      context "when each vulnerable ref has its own fix" do
        let(:security_advisories) do
          [
            Dependabot::SecurityAdvisory.new(
              dependency_name: dependency_name,
              package_manager: "github_actions",
              vulnerable_versions: [
                Dependabot::GithubActions::Requirement.new("< 2.7.0"),
                Dependabot::GithubActions::Requirement.new(">= 3.5.2, < 3.6.0")
              ]
            )
          ]
        end

        before do
          body = fixture("git", "upload_packs", upload_pack_fixture)
                 .sub(/0000\z/, "003e#{'c' * 40} refs/tags/v3.6.0\n0000")
          stub_request(:get, service_pack_url).to_return(
            status: 200,
            body: body,
            headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
          )
        end

        it "updates each ref to its lowest safe release" do
          expect(updated_requirements.map { |req| req.dig(:source, :ref) })
            .to eq(%w(v2.7.0 v3.6.0))
        end

        context "when SHA pinning is enabled" do
          let(:options) { { github_actions_pin_to_sha: true } }

          it "reports the selected security fix version instead of the SHA" do
            expect(checker.lowest_security_fix_version.to_s).to eq("2.7.0")
            expect(checker.lowest_resolvable_security_fix_version.to_s).to eq("2.7.0")
          end
        end

        context "when the newer ref is a floating tag" do
          let(:security_advisories) do
            [
              Dependabot::SecurityAdvisory.new(
                dependency_name: dependency_name,
                package_manager: "github_actions",
                vulnerable_versions: [
                  Dependabot::GithubActions::Requirement.new("< 2.7.0"),
                  Dependabot::GithubActions::Requirement.new(">= 3.1.0, < 3.6.0")
                ]
              )
            ]
          end

          before do
            dependency.requirements.last[:source][:ref] = "v3"
          end

          it "finds a fix above the release the tag points at" do
            expect(updated_requirements.map { |req| req.dig(:source, :ref) })
              .to eq(%w(v2.7.0 v3.6.0))
          end

          it "resolves the current floating ref once while checking security candidates" do
            helper = checker.send(:git_helper)
            source_checker = helper.git_commit_checker_for(dependency.requirements.last[:source])
            allow(checker).to receive(:git_helper).and_return(helper)
            expect(source_checker).to receive(:head_commit_for_local_branch).with("v3").once.and_call_original

            updated_requirements
          end

          it "shares current-ref resolution across distinct sources with the same URL and ref" do
            source = dependency.requirements.last[:source]
            duplicate_source = source.merge(branch: "main")
            dependency.requirements << dependency.requirements.last.merge(source: duplicate_source)

            helper = checker.send(:git_helper)
            source_checker = helper.git_commit_checker_for(source)
            duplicate_source_checker = helper.git_commit_checker_for(duplicate_source)
            expect(duplicate_source_checker).not_to equal(source_checker)
            allow(checker).to receive(:git_helper).and_return(helper)
            expect(source_checker).to receive(:head_commit_for_local_branch).with("v3").once.and_call_original
            expect(duplicate_source_checker).not_to receive(:head_commit_for_local_branch)

            updated_requirements
          end
        end
      end

      context "when a floating fix points at a vulnerable release" do
        let(:security_advisories) do
          [
            Dependabot::SecurityAdvisory.new(
              dependency_name: dependency_name,
              package_manager: "github_actions",
              vulnerable_versions: [
                Dependabot::GithubActions::Requirement.new("< 2.2.0"),
                Dependabot::GithubActions::Requirement.new(">= 2.7.0, < 2.8.0"),
                Dependabot::GithubActions::Requirement.new(">= 3.5.0, < 3.7.0")
              ]
            )
          ]
        end

        before do
          dependency.requirements.last[:source][:ref] = "v2"
        end

        context "when the selected floating candidate resolves to a vulnerable release" do
          let(:security_advisories) do
            [
              Dependabot::SecurityAdvisory.new(
                dependency_name: dependency_name,
                package_manager: "github_actions",
                vulnerable_versions: [
                  Dependabot::GithubActions::Requirement.new(">= 3.5.0, < 3.7.0"),
                  Dependabot::GithubActions::Requirement.new(">= 4.1.0, < 4.3.0")
                ]
              )
            ]
          end
          let(:unsafe_floating_candidate) do
            Dependabot::GithubActions::Package::ReleaseCandidate.from_details(
              Dependabot::GitTagDetails.new(
                tag: "v4",
                version: Dependabot::GithubActions::Version.new("4"),
                commit_sha: "e" * 40
              )
            )
          end
          let(:safe_candidate) do
            Dependabot::GithubActions::Package::ReleaseCandidate.from_details(
              Dependabot::GitTagDetails.new(
                tag: "v3.7.0",
                version: Dependabot::GithubActions::Version.new("3.7.0"),
                commit_sha: "f" * 40
              )
            )
          end
          let(:finder) { double(lowest_security_fix_release: unsafe_floating_candidate) }
          let(:per_ref_finder) { double(lowest_security_fix_releases: [safe_candidate]) }
          let(:dependency) do
            Dependabot::Dependency.new(
              name: dependency_name,
              version: "3.6.0",
              package_manager: "github_actions",
              requirements: [{
                requirement: nil,
                groups: [],
                file: ".github/workflows/workflow.yml",
                metadata: { declaration_string: "#{dependency_name}@v3.6.0" },
                source: {
                  type: "git",
                  url: "https://github.com/#{dependency_name}",
                  ref: "v3.6.0",
                  branch: nil
                }
              }]
            )
          end

          before do
            dependency.requirements.last[:source][:ref] = "v3.6.0"
            body = fixture("git", "upload_packs", upload_pack_fixture)
                   .sub(
                     /0000\z/,
                     "003e#{'e' * 40} refs/tags/v4\n003e#{'e' * 40} refs/tags/v4.2.0\n" \
                     "003e#{'f' * 40} refs/tags/v3.7.0\n0000"
                   )
            stub_request(:get, service_pack_url).to_return(
              status: 200,
              body: body,
              headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
            )
            allow(checker).to receive_messages(
              latest_version_finder: finder,
              build_latest_version_finder: per_ref_finder,
              vulnerable?: true
            )
          end

          it "rejects the vulnerable candidate and selects a safe per-ref release" do
            expect(updated_requirements.map { |req| req.dig(:source, :ref) }).to eq(["v3.7.0"])
          end
        end

        # `v3` looks safe as version 3 but points at the vulnerable v3.5.2 release.
        it "moves to the lowest release that is actually safe" do
          expect(updated_requirements.map { |req| req.dig(:source, :ref) })
            .to eq(%w(v2.2.0 v3.0.0))
        end

        context "when a later floating candidate is safe" do
          let(:security_advisories) do
            [
              Dependabot::SecurityAdvisory.new(
                dependency_name: dependency_name,
                package_manager: "github_actions",
                vulnerable_versions: [
                  Dependabot::GithubActions::Requirement.new("< 2.2.0"),
                  Dependabot::GithubActions::Requirement.new(">= 3.5.0, < 4.0.0"),
                  Dependabot::GithubActions::Requirement.new(">= 4.1.0, < 5.0.0")
                ]
              )
            ]
          end
          let(:later_candidate) do
            Dependabot::GithubActions::Package::ReleaseCandidate.from_details(
              Dependabot::GitTagDetails.new(
                tag: "v5.0.0",
                version: Dependabot::GithubActions::Version.new("5.0.0"),
                commit_sha: "f" * 40
              )
            )
          end
          let(:rejected_candidate) do
            Dependabot::GithubActions::Package::ReleaseCandidate.from_details(
              Dependabot::GitTagDetails.new(
                tag: "v4",
                version: Dependabot::GithubActions::Version.new("4"),
                commit_sha: "e" * 40
              )
            )
          end
          let(:latest_finder) do
            double(
              lowest_security_fix_release: Dependabot::GithubActions::Package::ReleaseCandidate.from_details(
                Dependabot::GitTagDetails.new(
                  tag: "v2.2.0",
                  version: Dependabot::GithubActions::Version.new("2.2.0"),
                  commit_sha: "a" * 40
                )
              )
            )
          end
          let(:per_ref_finder) do
            double(
              lowest_security_fix_release: rejected_candidate,
              lowest_security_fix_releases: [rejected_candidate, later_candidate]
            )
          end
          let(:git_metadata_fetcher) do
            instance_double(
              Dependabot::GitMetadataFetcher,
              refs_for_upload_pack: [
                Dependabot::GitRef.new(
                  name: "v4.2.0",
                  commit_sha: "e" * 40,
                  ref_sha: "e" * 40,
                  ref_type: Dependabot::RefType::Tag
                )
              ]
            )
          end

          before do
            dependency.requirements.last[:source][:ref] = "v3.6.0"
            body = fixture("git", "upload_packs", upload_pack_fixture)
                   .sub(
                     /0000\z/,
                     "003a#{'e' * 40} refs/tags/v4\n003e#{'e' * 40} refs/tags/v4.2.0\n" \
                     "003e#{'f' * 40} refs/tags/v5.0.0\n0000"
                   )
            stub_request(:get, service_pack_url).to_return(
              status: 200,
              body: body,
              headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
            )
            allow(checker).to receive_messages(
              latest_version_finder: latest_finder,
              build_latest_version_finder: per_ref_finder,
              git_metadata_fetcher: git_metadata_fetcher,
              vulnerable?: true
            )
          end

          it "continues after rejecting the floating v4 tag that resolves to a vulnerable release" do
            expect(updated_requirements.map { |req| req.dig(:source, :ref) })
              .to eq(%w(v2.2.0 v5.0.0))
          end
        end
      end

      context "when the newer ref is safe" do
        let(:security_advisories) do
          [
            Dependabot::SecurityAdvisory.new(
              dependency_name: dependency_name,
              package_manager: "github_actions",
              vulnerable_versions: [
                Dependabot::GithubActions::Requirement.new("< 2.7.0")
              ]
            )
          ]
        end

        it "updates the vulnerable ref while preserving the safe ref" do
          expect(updated_requirements.map { |req| req.dig(:source, :ref) })
            .to eq(%w(v2.7.0 v3.5.2))
        end
      end
    end

    context "when a floating ref needs a newer security fix than the dependency-wide one" do
      let(:dependency_name) { "actions/checkout" }
      let(:upload_pack_fixture) { "checkout" }
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "github_actions",
            vulnerable_versions: [
              Dependabot::GithubActions::Requirement.new(">= 3.5.0, < 3.7.0"),
              Dependabot::GithubActions::Requirement.new(">= 4.0.0, < 4.1.0")
            ]
          )
        ]
      end
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "3",
          package_manager: "github_actions",
          requirements: [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            metadata: { declaration_string: "actions/checkout@v3" },
            source: {
              type: "git",
              url: "https://github.com/actions/checkout",
              ref: "v3",
              branch: nil
            }
          }]
        )
      end

      before do
        body = fixture("git", "upload_packs", upload_pack_fixture)
               .sub(
                 /0000\z/,
                 "003e#{'b' * 40} refs/tags/v3.3.0\n003e#{'c' * 40} refs/tags/v3.6.0\n" \
                 "003e#{'d' * 40} refs/tags/v3.7.0\n" \
                 "003a#{'e' * 40} refs/tags/v4\n0000"
               )
        stub_request(:get, service_pack_url).to_return(
          status: 200,
          body: body,
          headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
        )
      end

      # `v4` is vulnerable too, and `v3` points at the vulnerable v3.5.2, so the
      # dependency-wide v3.0.1 would be a downgrade.
      it "reports the fix the ref actually moves to" do
        expect(updated_requirements.map { |req| req.dig(:source, :ref) }).to eq(%w(v3.7.0))
        expect(checker.lowest_security_fix_version.to_s).to eq("3.7.0")
        expect(checker.updated_dependencies(requirements_to_unlock: :own).first.version).to eq("3.7.0")
      end

      it "reuses the security-fix finder when requirements are recalculated" do
        finder_count = 0
        allow(Dependabot::GithubActions::UpdateChecker::LatestVersionFinder)
          .to receive(:new).and_wrap_original do |method, **kwargs|
            finder_count += 1
            method.call(**kwargs)
          end

        checker.updated_requirements
        finder_count_after_first_call = finder_count
        checker.updated_requirements

        expect(finder_count).to eq(finder_count_after_first_call)
      end

      context "when refs with different prefixes share a security floor" do
        let(:dependency) do
          Dependabot::Dependency.new(
            name: dependency_name,
            version: "3.6.0",
            package_manager: "github_actions",
            requirements: %w(v3.6.0 release-3.6.0).map do |ref|
              {
                requirement: nil,
                groups: [],
                file: ".github/workflows/workflow.yml",
                metadata: { declaration_string: "#{dependency_name}@#{ref}" },
                source: {
                  type: "git",
                  url: "https://github.com/#{dependency_name}",
                  ref: ref,
                  branch: nil
                }
              }
            end
          )
        end

        before do
          tag_refs = {
            "v3.6.0" => "c" * 40,
            "v3.7.0" => "d" * 40,
            "release-3.6.0" => "a" * 40,
            "release-3.7.0" => "b" * 40
          }
          packet_lines = tag_refs.map do |tag, sha|
            line = "#{sha} refs/tags/#{tag}\n"
            "#{format('%04x', line.bytesize + 4)}#{line}"
          end.join
          body = fixture("git", "upload_packs", upload_pack_fixture).sub(/0000\z/, "#{packet_lines}0000")
          stub_request(:get, service_pack_url).to_return(
            status: 200,
            body: body,
            headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
          )
        end

        it "uses a separate finder for each source prefix" do
          expect(updated_requirements.map { |req| req.source_string("ref") })
            .to eq(%w(v3.7.0 release-3.7.0))
        end
      end

      context "when a safe ref is retained" do
        let(:security_advisories) do
          [
            Dependabot::SecurityAdvisory.new(
              dependency_name: dependency_name,
              package_manager: "github_actions",
              vulnerable_versions: [
                Dependabot::GithubActions::Requirement.new(">= 3.5.0, < 3.7.0"),
                Dependabot::GithubActions::Requirement.new(">= 4.0.0, < 4.1.0")
              ]
            )
          ]
        end
        let(:dependency) do
          Dependabot::Dependency.new(
            name: dependency_name,
            version: "3",
            package_manager: "github_actions",
            requirements: %w(v3 v3.4.0).map do |ref|
              {
                requirement: nil,
                groups: [],
                file: ".github/workflows/workflow.yml",
                metadata: { declaration_string: "actions/checkout@#{ref}" },
                source: {
                  type: "git",
                  url: "https://github.com/actions/checkout",
                  ref: ref,
                  branch: nil
                }
              }
            end
          )
        end

        it "reports the combined version of all resulting refs" do
          expect(updated_requirements.map { |req| req.dig(:source, :ref) }).to eq(%w(v3.7.0 v3.4.0))
          expect(checker.lowest_security_fix_version.to_s).to eq("3.4.0")
          expect(checker.updated_dependencies(requirements_to_unlock: :own).first.version).to eq("3.4.0")
        end
      end

      context "when a retained safe floating ref has a version-like prefix" do
        let(:security_advisories) do
          [
            Dependabot::SecurityAdvisory.new(
              dependency_name: dependency_name,
              package_manager: "github_actions",
              vulnerable_versions: [
                Dependabot::GithubActions::Requirement.new(">= 3.5.0, < 3.7.0"),
                Dependabot::GithubActions::Requirement.new(">= 4.0.0, < 4.1.0")
              ]
            )
          ]
        end
        let(:dependency) do
          Dependabot::Dependency.new(
            name: dependency_name,
            version: "3.6.0",
            package_manager: "github_actions",
            requirements: %w(v3 release-3.4.0).map do |ref|
              {
                requirement: nil,
                groups: [],
                file: ".github/workflows/workflow.yml",
                metadata: { declaration_string: "actions/checkout@#{ref}" },
                source: {
                  type: "git",
                  url: "https://github.com/actions/checkout",
                  ref: ref,
                  branch: nil
                }
              }
            end
          )
        end

        it "reports the fix version represented by the updated versioned ref" do
          updated_dependency = checker.updated_dependencies(requirements_to_unlock: :own).first

          expect(updated_dependency.requirements.map { |req| req.source_string("ref") })
            .to eq(%w(v3.7.0 release-3.4.0))
          expect(checker.lowest_security_fix_version.to_s).to eq("3.7.0")
          expect(updated_dependency.version.to_s).to eq("3.7.0")
        end
      end
    end

    context "when security refs are bound to different hosts" do
      let(:dependency_name) { "actions/checkout" }
      let(:first_source_url) { "https://github.com/actions/checkout" }
      let(:second_source_url) { "https://github.enterprise.example/actions/checkout" }
      let(:second_ref_commit) { "b" * 40 }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "3.6.0",
          package_manager: "github_actions",
          requirements: [
            ["v3.6.0", first_source_url],
            ["v3", second_source_url]
          ].map do |ref, url|
            {
              requirement: nil,
              groups: [],
              file: ".github/workflows/workflow.yml",
              metadata: { declaration_string: "#{dependency_name}@#{ref}" },
              source: { type: "git", url: url, ref: ref, branch: nil }
            }
          end
        )
      end
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "github_actions",
            vulnerable_versions: [
              Dependabot::GithubActions::Requirement.new(">= 3.0.0, < 3.7.0")
            ]
          )
        ]
      end
      let(:security_fix) do
        Dependabot::GithubActions::Package::ReleaseCandidate.from_details(
          Dependabot::GitTagDetails.new(
            tag: "v3.7.0",
            version: Dependabot::GithubActions::Version.new("3.7.0"),
            commit_sha: "c" * 40
          )
        )
      end
      let(:source_checkers) do
        {
          first_source_url => double(
            git_dependency?: true,
            pinned_ref_looks_like_version?: true,
            pinned_ref_looks_like_commit_sha?: false,
            most_specific_tag_equivalent_to_pinned_ref: "3.6.0"
          ),
          second_source_url => double(
            git_dependency?: true,
            pinned_ref_looks_like_version?: true,
            pinned_ref_looks_like_commit_sha?: false,
            dependency_source_details: double(url: second_source_url),
            head_commit_for_local_branch: second_ref_commit
          )
        }
      end
      let(:source_metadata_fetchers) do
        {
          first_source_url => double(refs_for_upload_pack: []),
          second_source_url => double(
            refs_for_upload_pack: [
              Dependabot::GitRef.new(
                name: "v3.9.0",
                commit_sha: second_ref_commit,
                ref_sha: second_ref_commit,
                ref_type: Dependabot::RefType::Tag
              )
            ]
          )
        }
      end

      before do
        helper = double
        allow(helper).to receive(:git_commit_checker_for) do |source|
          source_checkers.fetch(source.fetch(:url))
        end
        allow(helper).to receive(:git_commit_checker)
          .and_return(source_checkers.fetch(first_source_url))
        allow(checker).to receive_messages(
          git_helper: helper,
          latest_version_finder: double(lowest_security_fix_release: security_fix),
          build_latest_version_finder: double(lowest_security_fix_releases: [security_fix]),
          git_metadata_fetcher: source_metadata_fetchers.fetch(first_source_url)
        )
        allow(Dependabot::GitMetadataFetcher).to receive(:new) do |url:, **_options|
          source_metadata_fetchers.fetch(url)
        end
      end

      it "uses the source host's tags to avoid downgrading its floating ref" do
        expect(updated_requirements.map { |req| req.source_string("ref") })
          .to eq(%w(v3.7.0 v3))
      end
    end

    context "when a floating minor ref is newer than the selected release" do
      let(:dependency_name) { "actions/checkout" }
      let(:current_ref) { "v1.1" }
      let(:selected_tag) { "v1.0.4" }
      let(:selected_version) { "1.0.4" }
      let(:current_tags) { ["v1.1.0"] }
      let(:current_tag) { "v1.1.0" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.0.1",
          package_manager: "github_actions",
          requirements: [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            metadata: { declaration_string: "#{dependency_name}@#{current_ref}" },
            source: {
              type: "git",
              url: "https://github.com/#{dependency_name}",
              ref: current_ref,
              branch: nil
            }
          }]
        )
      end
      let(:release) do
        Dependabot::GitTagDetails.new(
          tag: selected_tag,
          version: Dependabot::GithubActions::Version.new(selected_version),
          commit_sha: "selected-commit"
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          pinned_ref_looks_like_version?: true,
          pinned_ref_looks_like_commit_sha?: false,
          most_specific_tag_equivalent_to_pinned_ref: current_tag,
          head_commit_for_local_branch: "current-commit"
        )
      end
      let(:git_helper) do
        instance_double(
          Dependabot::GithubActions::Helpers::Githelper,
          git_commit_checker_for: source_checker
        )
      end
      let(:finder) do
        instance_double(
          Dependabot::GithubActions::UpdateChecker::LatestVersionFinder,
          lowest_security_fix_release: nil,
          latest_version_tag_respecting_cooldown: release
        )
      end
      let(:release_tags) do
        current_tags.map do |tag|
          Dependabot::GitRef.new(
            name: tag,
            commit_sha: "current-commit",
            ref_sha: "current-commit",
            ref_type: Dependabot::RefType::Tag
          )
        end
      end

      before do
        allow(checker).to receive_messages(
          git_commit_checker: instance_double(Dependabot::GitCommitChecker, git_dependency?: true),
          git_helper: git_helper,
          latest_version_finder: finder,
          git_metadata_fetcher: instance_double(
            Dependabot::GitMetadataFetcher,
            refs_for_upload_pack: release_tags
          )
        )
      end

      it "keeps the minor ref when the selected release is older" do
        expect(updated_requirements.first.dig(:source, :ref)).to eq("v1.1")
      end

      context "when the selected ref is the major tag" do
        let(:current_ref) { "v3.1" }
        let(:selected_tag) { "v3" }
        let(:selected_version) { "3" }
        let(:current_tags) { ["v3.1.0"] }
        let(:current_tag) { "v3.1.0" }

        it "does not move the floating minor ref back to its major tag" do
          expect(updated_requirements.first.dig(:source, :ref)).to eq("v3.1")
        end
      end

      context "when the current ref is a prerelease" do
        let(:current_ref) { "v1.2-rc1" }
        let(:selected_tag) { "v1.1" }
        let(:selected_version) { "1.1" }

        it "keeps the prerelease instead of moving back to an older stable release" do
          expect(updated_requirements.first.dig(:source, :ref)).to eq("v1.2-rc1")
        end

        context "when a stable release succeeds the prerelease" do
          let(:selected_tag) { "v1.2.0" }
          let(:selected_version) { "1.2.0" }

          it "updates to the stable release" do
            expect(updated_requirements.first.dig(:source, :ref)).to eq("v1.2.0")
          end
        end
      end
    end

    context "when a version ref has a nonstandard prefix" do
      let(:dependency_name) { "actions/checkout" }
      let(:current_ref) { "release-1.0.0" }
      let(:selected_tag) { "v1.1.0" }
      let(:selected_version) { "1.1.0" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.0.0",
          package_manager: "github_actions",
          requirements: [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            metadata: { declaration_string: "#{dependency_name}@#{current_ref}" },
            source: {
              type: "git",
              url: "https://github.com/#{dependency_name}",
              ref: current_ref,
              branch: nil
            }
          }]
        )
      end
      let(:release) do
        Dependabot::GitTagDetails.new(
          tag: selected_tag,
          version: Dependabot::GithubActions::Version.new(selected_version),
          commit_sha: "selected-commit"
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          pinned_ref_looks_like_version?: true,
          pinned_ref_looks_like_commit_sha?: false,
          most_specific_tag_equivalent_to_pinned_ref: current_ref,
          head_commit_for_local_branch: "current-commit"
        )
      end
      let(:git_helper) do
        instance_double(
          Dependabot::GithubActions::Helpers::Githelper,
          git_commit_checker_for: source_checker
        )
      end
      let(:finder) do
        instance_double(
          Dependabot::GithubActions::UpdateChecker::LatestVersionFinder,
          lowest_security_fix_release: nil,
          latest_version_tag_respecting_cooldown: release
        )
      end

      before do
        allow(checker).to receive_messages(
          git_commit_checker: instance_double(Dependabot::GitCommitChecker, git_dependency?: true),
          git_helper: git_helper,
          latest_version_finder: finder
        )
      end

      it "parses the current ref using GitCommitChecker's version rules" do
        expect(updated_requirements.first.dig(:source, :ref)).to eq("v1.1.0")
      end

      context "when the selected release has a nonstandard prefix" do
        let(:current_ref) { "v1.0.0" }
        let(:selected_tag) { "release-1.1.0" }

        it "uses the release's parsed version for comparison" do
          expect(updated_requirements.first.dig(:source, :ref)).to eq("release-1.1.0")
        end
      end
    end

    context "when a floating ref shares a commit with tags from different majors" do
      let(:dependency_name) { "actions/checkout" }
      let(:current_ref) { "v1" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1",
          package_manager: "github_actions",
          requirements: [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            metadata: { declaration_string: "#{dependency_name}@#{current_ref}" },
            source: {
              type: "git",
              url: "https://github.com/#{dependency_name}",
              ref: current_ref,
              branch: nil
            }
          }]
        )
      end
      let(:release) do
        Dependabot::GitTagDetails.new(
          tag: "v2.0.0",
          version: Dependabot::GithubActions::Version.new("2.0.0"),
          commit_sha: "target-commit"
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          pinned_ref_looks_like_version?: true,
          pinned_ref_looks_like_commit_sha?: false,
          most_specific_tag_equivalent_to_pinned_ref: "v3.0.0",
          head_commit_for_local_branch: "current-commit"
        )
      end
      let(:git_helper) do
        instance_double(
          Dependabot::GithubActions::Helpers::Githelper,
          git_commit_checker_for: source_checker
        )
      end
      let(:finder) do
        instance_double(
          Dependabot::GithubActions::UpdateChecker::LatestVersionFinder,
          lowest_security_fix_release: nil,
          latest_version_tag_respecting_cooldown: release
        )
      end
      let(:release_tags) do
        %w(v1.1.0 v3.0.0).map do |tag|
          Dependabot::GitRef.new(
            name: tag,
            commit_sha: "current-commit",
            ref_sha: "current-commit",
            ref_type: Dependabot::RefType::Tag
          )
        end
      end

      before do
        allow(checker).to receive_messages(
          git_commit_checker: instance_double(Dependabot::GitCommitChecker, git_dependency?: true),
          git_helper: git_helper,
          latest_version_finder: finder,
          git_metadata_fetcher: instance_double(
            Dependabot::GitMetadataFetcher,
            refs_for_upload_pack: release_tags
          )
        )
      end

      it "compares the current floating ref only with tags on its release line" do
        expect(updated_requirements.first.dig(:source, :ref)).to eq("v2.0.0")
      end
    end

    context "when full version tags sharing a commit would result in a downgrade" do
      let(:dependency_name) { "actions/checkout" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "6.0.3",
          package_manager: "github_actions",
          requirements: [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            metadata: { declaration_string: "actions/checkout@v7.0.1" },
            source: {
              type: "git",
              url: "https://github.com/actions/checkout",
              ref: "v7.0.1",
              branch: nil
            }
          }]
        )
      end
      let(:release) do
        Dependabot::GitTagDetails.new(
          tag: "v6.1.0",
          version: Dependabot::GithubActions::Version.new("6.1.0"),
          commit_sha: "same-commit"
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          pinned_ref_looks_like_version?: true,
          pinned_ref_looks_like_commit_sha?: false
        )
      end
      let(:git_helper) do
        instance_double(
          Dependabot::GithubActions::Helpers::Githelper,
          git_commit_checker_for: source_checker
        )
      end
      let(:finder) do
        instance_double(
          Dependabot::GithubActions::UpdateChecker::LatestVersionFinder,
          lowest_security_fix_release: nil,
          latest_version_tag_respecting_cooldown: release
        )
      end

      before do
        allow(checker).to receive_messages(
          git_commit_checker: instance_double(Dependabot::GitCommitChecker, git_dependency?: true),
          git_helper: git_helper,
          latest_version_finder: finder
        )
      end

      it "compares the release tags' versions instead of their shared commit" do
        expect(updated_requirements.first.dig(:source, :ref)).to eq("v7.0.1")
      end
    end

    context "when a floating tag resolves to an unprefixed release tag" do
      let(:dependency_name) { "actions/checkout" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "6.0.3",
          package_manager: "github_actions",
          requirements: [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            metadata: { declaration_string: "actions/checkout@v7" },
            source: {
              type: "git",
              url: "https://github.com/actions/checkout",
              ref: "v7",
              branch: nil
            }
          }]
        )
      end
      let(:release) do
        Dependabot::GitTagDetails.new(
          tag: "v6",
          version: Dependabot::GithubActions::Version.new("6"),
          commit_sha: "target-commit"
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          pinned_ref_looks_like_version?: true,
          pinned_ref_looks_like_commit_sha?: false,
          most_specific_tag_equivalent_to_pinned_ref: "v7.0.1",
          head_commit_for_local_branch: "current-commit"
        )
      end
      let(:git_helper) do
        instance_double(
          Dependabot::GithubActions::Helpers::Githelper,
          git_commit_checker_for: source_checker
        )
      end
      let(:finder) do
        instance_double(
          Dependabot::GithubActions::UpdateChecker::LatestVersionFinder,
          lowest_security_fix_release: nil,
          latest_version_tag_respecting_cooldown: release
        )
      end
      let(:release_tags) do
        [
          Dependabot::GitRef.new(
            name: "6.1.0",
            commit_sha: "target-commit",
            ref_sha: "target-commit",
            ref_type: Dependabot::RefType::Tag
          )
        ]
      end

      before do
        allow(checker).to receive_messages(
          git_commit_checker: instance_double(Dependabot::GitCommitChecker, git_dependency?: true),
          git_helper: git_helper,
          latest_version_finder: finder,
          git_metadata_fetcher: instance_double(
            Dependabot::GitMetadataFetcher,
            refs_for_upload_pack: release_tags
          )
        )
      end

      it "keeps the higher version branch instead of downgrading it" do
        expect(updated_requirements.first.dig(:source, :ref)).to eq("v7")
      end
    end

    context "when version tags share a commit" do
      let(:dependency_name) { "actions/checkout" }
      let(:current_ref) { "v6.1.1" }
      let(:release_tag) { "v6.1.0" }
      let(:shared_tags) { %w(v6.1.0 v6.1.1) }
      let(:shared_branches) { [] }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: current_ref.delete_prefix("v"),
          package_manager: "github_actions",
          requirements: [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            metadata: { declaration_string: "#{dependency_name}@#{current_ref}" },
            source: {
              type: "git",
              url: "https://github.com/#{dependency_name}",
              ref: current_ref,
              branch: nil
            }
          }]
        )
      end
      let(:release) do
        Dependabot::GitTagDetails.new(
          tag: release_tag,
          version: Dependabot::GithubActions::Version.new(release_tag.delete_prefix("v")),
          commit_sha: "shared-commit"
        )
      end
      let(:source_checker) do
        instance_double(
          Dependabot::GitCommitChecker,
          pinned_ref_looks_like_version?: true,
          pinned_ref_looks_like_commit_sha?: false,
          head_commit_for_local_branch: "shared-commit"
        )
      end
      let(:finder) do
        instance_double(
          Dependabot::GithubActions::UpdateChecker::LatestVersionFinder,
          lowest_security_fix_release: nil,
          latest_version_tag_respecting_cooldown: release
        )
      end
      let(:shared_refs) do
        { Dependabot::RefType::Tag => shared_tags, Dependabot::RefType::Head => shared_branches }
          .flat_map do |ref_type, names|
            names.map do |name|
              Dependabot::GitRef.new(
                name: name,
                commit_sha: "shared-commit",
                ref_sha: "shared-commit",
                ref_type: ref_type
              )
            end
          end
      end

      before do
        allow(checker).to receive_messages(
          git_commit_checker: instance_double(Dependabot::GitCommitChecker, git_dependency?: true),
          git_helper: instance_double(
            Dependabot::GithubActions::Helpers::Githelper,
            git_commit_checker_for: source_checker
          ),
          latest_version_finder: finder,
          git_metadata_fetcher: instance_double(
            Dependabot::GitMetadataFetcher,
            refs_for_upload_pack: shared_refs
          )
        )
      end

      it "compares a full version release by its own tag" do
        expect(updated_requirements.first.dig(:source, :ref)).to eq("v6.1.1")
      end

      context "when a floating release shares a commit with a differently prefixed tag" do
        let(:current_ref) { "v1.5.0" }
        let(:release_tag) { "v1" }
        let(:shared_tags) { %w(v1.1.0 tool/v1.9.0) }

        it "resolves the release using tags with its own prefix" do
          expect(updated_requirements.first.dig(:source, :ref)).to eq("v1.5.0")
        end
      end

      context "when a floating release shares a commit with a version-named branch" do
        let(:current_ref) { "v1.5.0" }
        let(:release_tag) { "v1" }
        let(:shared_tags) { %w(v1 v1.1.0) }
        let(:shared_branches) { %w(v1.9.0) }

        it "resolves the release using tags only" do
          expect(updated_requirements.first.dig(:source, :ref)).to eq("v1.5.0")
        end
      end

      context "when a floating minor release shares a commit with a newer minor tag" do
        let(:current_ref) { "v1.3.0" }
        let(:release_tag) { "v1.2" }
        let(:shared_tags) { %w(v1.2.4 v1.4.0) }

        it "resolves the release using tags on its minor line" do
          expect(updated_requirements.first.dig(:source, :ref)).to eq("v1.3.0")
        end
      end

      context "when a floating major release shares a commit with only a minor tag" do
        let(:current_ref) { "v2.3" }
        let(:release_tag) { "v2" }
        let(:shared_tags) { %w(v2 v2.4) }

        it "resolves the release using the minor tag" do
          expect(updated_requirements.first.dig(:source, :ref)).to eq("v2")
        end

        context "when the current ref is newer than that minor tag" do
          let(:current_ref) { "v2.5.0" }

          it "keeps the current ref" do
            expect(updated_requirements.first.dig(:source, :ref)).to eq("v2.5.0")
          end
        end
      end

      context "when a floating current ref shares a commit with a differently prefixed tag" do
        let(:current_ref) { "v1" }
        let(:release_tag) { "v1.5.0" }
        let(:shared_tags) { %w(v1.1.0 tool/v1.9.0) }

        it "resolves the current ref using tags with its own prefix" do
          expect(updated_requirements.first.dig(:source, :ref)).to eq("v1.5.0")
        end
      end

      context "when a floating current ref shares a commit with a version-named branch" do
        let(:current_ref) { "v1" }
        let(:release_tag) { "v1.5.0" }
        let(:shared_tags) { %w(v1 v1.1.0) }
        let(:shared_branches) { %w(v1.9.0) }

        it "resolves the current ref using tags only" do
          expect(updated_requirements.first.dig(:source, :ref)).to eq("v1.5.0")
        end
      end
    end

    context "when an untagged SHA ends in a date-like sequence alongside a tag ref" do
      let(:dependency_name) { "actions/checkout" }
      let(:upload_pack_fixture) { "checkout" }
      let(:current_sha) { "abcdef0123456789abcdef012345678920240115" }
      let(:maintenance_head_sha) { "a095bcc56b7c2baf48f3ac70d6d6782f4f553222" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: nil,
          package_manager: "github_actions",
          requirements: {
            "release.yml" => "v3.1.0",
            "ci.yml" => current_sha,
            "build.yml" => current_sha
          }.map do |file, ref|
            {
              requirement: nil,
              groups: [],
              file: ".github/workflows/#{file}",
              metadata: { declaration_string: "#{dependency_name}@#{ref}" },
              source: {
                type: "git",
                url: "https://github.com/#{dependency_name}",
                ref: ref,
                branch: nil
              }
            }
          end
        )
      end

      before do
        body = fixture("git", "upload_packs", upload_pack_fixture)
               .sub(/0000\z/, "003e#{maintenance_head_sha} refs/heads/maintenance\n0000")
        stub_request(:get, service_pack_url).to_return(
          status: 200,
          body: body,
          headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
        )

        allow(Dir).to receive(:chdir).and_yield

        allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
          .with(%r{git clone --no-checkout --filter=tree:0 --no-recurse-submodules https://github\.com/actions/checkout},
                any_args)
          .and_return("")

        allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
          .with("git branch --remotes --contains #{current_sha}",
                fingerprint: "git branch --remotes --contains <sha>")
          .and_return("  origin/maintenance\n")
      end

      it "resolves the SHA against its own source ref instead of the first requirement" do
        expect(Dependabot::GithubActions::RepositoryCloner).to receive(:clone).once.and_call_original

        expect(updated_requirements.map { |req| req.dig(:source, :ref) })
          .to eq(["v3.5.2", maintenance_head_sha, maintenance_head_sha])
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

    context "when a prerelease ref shares a commit with a higher release tag" do
      let(:dependency_name) { "actions/checkout" }
      let(:upload_pack_fixture) { "checkout" }
      let(:reference) { "v1.2-rc1" }
      let(:dependency_version) { "1.2.pre.rc1" }
      let(:ignored_versions) { [">= 1.2.1"] }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: dependency_version,
          package_manager: "github_actions",
          requirements: [{
            requirement: nil,
            groups: [],
            file: ".github/workflows/workflow.yml",
            metadata: { declaration_string: "#{dependency_name}@#{reference}" },
            source: {
              type: "git",
              url: "https://github.com/#{dependency_name}",
              ref: reference,
              branch: nil
            }
          }]
        )
      end

      before do
        body = fixture("git", "upload_packs", upload_pack_fixture)
               .sub(
                 /0000\z/,
                 "003f#{'a' * 40} refs/tags/v1.2.5\n0040#{'a' * 40} refs/tags/v1.2-rc1\n0000"
               )
        stub_request(:get, service_pack_url).to_return(
          status: 200,
          body: body,
          headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
        )
        security_fix = Dependabot::GithubActions::Package::ReleaseCandidate.from_details(
          Dependabot::GitTagDetails.new(
            tag: "v1.2.0",
            version: Dependabot::GithubActions::Version.new("1.2.0"),
            commit_sha: "b" * 40
          )
        )
        allow(checker).to receive_messages(
          vulnerable?: true,
          latest_version_finder: double(lowest_security_fix_release: security_fix)
        )
      end

      it "updates the prerelease to the fixed stable release" do
        expect(updated_requirements.first.dig(:source, :ref)).to eq("v1.2.0")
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

      context "when a security fix must preserve a safe floating path-based ref" do
        let(:security_advisories) do
          [
            Dependabot::SecurityAdvisory.new(
              dependency_name: "gopidesupavan/monorepo-actions/first/run@run/v1.0.0",
              package_manager: "github_actions",
              vulnerable_versions: [Dependabot::GithubActions::Requirement.new("< 2.0.0")]
            )
          ]
        end
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "gopidesupavan/monorepo-actions/first/run@run/v1.0.0",
            version: "1.0.0",
            requirements: %w(run/v1.0.0 run/v3).map do |ref|
              {
                requirement: nil,
                groups: [],
                file: ".github/workflows/workflow.yml",
                source: {
                  type: "git",
                  url: "https://github.com/gopidesupavan/monorepo-actions",
                  ref: ref,
                  branch: nil
                },
                metadata: { declaration_string: "gopidesupavan/monorepo-actions/first/run@#{ref}" }
              }
            end,
            package_manager: "github_actions"
          )
        end

        before do
          body = fixture("git", "upload_packs", "github-monorepo-path-based")
                 .sub(
                   /0000\z/,
                   "003eb36f6ae5b6b3d0907ee89b1c8b6590837698f642d refs/tags/run/v3\n0000"
                 )
          stub_request(:get, service_pack_url).to_return(
            status: 200,
            body: body,
            headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
          )
        end

        it "retains the safe floating ref while updating the vulnerable ref" do
          expect(updated_requirements.map { |req| req.dig(:source, :ref) })
            .to eq(%w(run/v2.0.0 run/v3))
        end
      end

      context "when SHA pinning is enabled" do
        let(:options) { { github_actions_pin_to_sha: true } }

        it "keeps the path-prefixed tag so its update stream remains identifiable" do
          expect(updated_requirements.first.dig(:source, :ref)).to eq("run/v3.0.0")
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
end
