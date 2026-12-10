# typed: true
# frozen_string_literal: true

require "dependabot/credential"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/github_actions/package/package_details_fetcher"
require "dependabot/github_actions/version"
require "dependabot/github_actions/requirement"
require "dependabot/package/package_release"
require "spec_helper"

RSpec.describe Dependabot::GithubActions::Package::PackageDetailsFetcher do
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
  let(:fetcher) do
    described_class.new(
      dependency: dependency,
      credentials: credentials,
      security_advisories: security_advisories,
      ignored_versions: ignored_versions,
      raise_on_ignored: raise_on_ignored
    )
  end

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

  describe "#latest_version" do
    subject(:latest_version) { fetcher.release_list_for_git_dependency }

    let(:tip_of_master) { "d963e800e3592dd31d6c76252092562d0bc7a3ba" }

    context "when given a dependency has a branch reference" do
      let(:reference) { "master" }

      it { is_expected.to eq(tip_of_master) }
    end

    context "when given a dependency has a tag reference" do
      let(:reference) { "v1.0.1" }

      it { is_expected.to eq(Dependabot::GithubActions::Version.new("1.1.0")) }

      context "when a full semver ref is already the latest version" do
        let(:reference) { "v1.1.0" }
        let(:dependency_version) { "1.1.0" }

        it "does not broaden the ref to an equivalent lower-precision tag" do
          expect(fetcher.latest_version_tag.tag).to eq("v1.1.0")
        end

        context "when the current full semver tag is no longer advertised" do
          before do
            checker = instance_double(
              Dependabot::GitCommitChecker,
              local_ref_for_latest_version_matching_existing_precision: Dependabot::GitTagDetails.new(
                tag: "v1.0.4",
                version: Dependabot::GithubActions::Version.new("1.0.4")
              ),
              local_ref_for_latest_version_lower_precision: Dependabot::GitTagDetails.new(
                tag: "v1.1",
                version: Dependabot::GithubActions::Version.new("1.1")
              )
            )
            allow(fetcher).to receive(:git_commit_checker).and_return(checker)
          end

          it "does not downgrade to the older full semver tag" do
            expect(fetcher.latest_version_tag.tag).to eq("v1.1")
          end
        end

        context "when a higher lower-precision ref is available" do
          let(:reference) { "v1.1.2" }
          let(:dependency_version) { "1.1.2" }

          before do
            checker = instance_double(
              Dependabot::GitCommitChecker,
              local_ref_for_latest_version_matching_existing_precision: Dependabot::GitTagDetails.new(
                tag: "v1.1.2",
                version: Dependabot::GithubActions::Version.new("1.1.2")
              ),
              local_ref_for_latest_version_lower_precision: Dependabot::GitTagDetails.new(
                tag: "v1.2",
                version: Dependabot::GithubActions::Version.new("1.2")
              )
            )
            allow(fetcher).to receive(:git_commit_checker).and_return(checker)
          end

          it "prefers the higher lower-precision ref over the unchanged matching-precision ref" do
            expect(fetcher.latest_version_tag.tag).to eq("v1.2")
          end
        end
      end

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
    end

    context "when a git commit SHA pointing to the tip of a branch not named like a version" do
      let(:upload_pack_fixture) { "setup-node" }
      let(:tip_of_master) { "d963e800e3592dd31d6c76252092562d0bc7a3ba" }
      let(:reference) { tip_of_master }

      it "considers the commit itself as the latest version" do
        expect(latest_version).to eq(tip_of_master)
      end
    end

    context "when a git commit SHA is not present in the cloned repository" do
      let(:reference) { "0123456789abcdef0123456789abcdef01234567" }

      before do
        allow(Dir).to receive(:chdir).and_yield

        allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
          .with(%r{git clone --no-checkout --filter=tree:0 --no-recurse-submodules https://github\.com/actions/setup-node},
                any_args)
          .and_return("")
      end

      context "when git reports that the commit is missing" do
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

        it { is_expected.to be_nil }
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

    context "when cloning the repository to find the branch of a pinned commit fails" do
      let(:reference) { "0123456789abcdef0123456789abcdef01234567" }

      before do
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
        expect { latest_version }.to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed) do |error|
          expect(error.sentry_context[:fingerprint])
            .to eq(["git clone --no-recurse-submodules <url> <path>"])
        end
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

      context "when pinned to an up to date commit in the default branch" do
        let(:reference) { latest_commit_in_main }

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

      context "when pinned to an up to date commit in a non default branch" do
        let(:reference) { latest_commit_in_devel }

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
    end
  end

  describe "#lowest_security_fix_version" do
    subject(:lowest_security_fix_version) { fetcher.lowest_security_fix_version_tag }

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
        expect(lowest_security_fix_version&.details).to have_attributes(
          { tag: "v1",
            version: Dependabot::GithubActions::Version.new("1.0.0"),
            commit_sha: "d0b521928fa734513b5cd9c7d9d8e09db50e884a",
            tag_sha: "d0b521928fa734513b5cd9c7d9d8e09db50e884a" }
        )
      end
    end

    context "with ignored versions" do
      let(:ignored_versions) { ["= 1.0.0"] }

      it "doesn't return ignored versions" do
        expect(lowest_security_fix_version&.details).to have_attributes(
          { commit_sha: "bb178d2de54771e6f9332a2b1d55546cf2bc3e08", tag: "v2",
            tag_sha: "bb178d2de54771e6f9332a2b1d55546cf2bc3e08",
            version: Dependabot::GithubActions::Version.new("2.0.0") }
        )
      end
    end

    context "when the preferred floating tag resolves to a vulnerable release" do
      let(:dependency_version) { "3.6.0" }
      let(:preferred_tag) do
        Dependabot::GitTagDetails.new(
          tag: "v4",
          version: Dependabot::GithubActions::Version.new("4"),
          commit_sha: "e" * 40
        )
      end
      let(:vulnerable_release_tag) do
        Dependabot::GitTagDetails.new(
          tag: "v4.2.0",
          version: Dependabot::GithubActions::Version.new("4.2.0"),
          commit_sha: "e" * 40
        )
      end
      let(:safe_full_precision_tag) do
        Dependabot::GitTagDetails.new(
          tag: "v5.0.0",
          version: Dependabot::GithubActions::Version.new("5.0.0"),
          commit_sha: "f" * 40
        )
      end
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "github_actions",
            vulnerable_versions: [
              Dependabot::GithubActions::Requirement.new(">= 4.1.0, < 4.3.0")
            ]
          )
        ]
      end

      before do
        checker = instance_double(
          Dependabot::GitCommitChecker,
          git_dependency?: true,
          local_tags_for_allowed_versions_matching_existing_precision: [preferred_tag],
          local_tags_for_allowed_versions: [preferred_tag, vulnerable_release_tag, safe_full_precision_tag]
        )
        allow(fetcher).to receive(:git_commit_checker).and_return(checker)
      end

      it "keeps safe full-precision releases after preferred candidates" do
        expect(fetcher.lowest_security_fix_version_tags.map { |candidate| candidate.details.tag })
          .to eq(%w(v4 v5.0.0))
      end
    end
  end

  describe "#allowed_version_tags_with_release_dates" do
    subject(:candidates) { fetcher.allowed_version_tags_with_release_dates }

    let(:older_tag) do
      Dependabot::GitTagDetails.new(
        tag: "v1",
        version: Dependabot::GithubActions::Version.new("1"),
        commit_sha: "older-commit",
        tag_sha: "older-tag"
      )
    end
    let(:latest_tag) do
      Dependabot::GitTagDetails.new(
        tag: "v2",
        version: Dependabot::GithubActions::Version.new("2"),
        commit_sha: "latest-commit",
        tag_sha: "latest-tag"
      )
    end

    before do
      checker = instance_double(
        Dependabot::GitCommitChecker,
        local_tags_for_allowed_versions: [older_tag, latest_tag]
      )
      allow(fetcher).to receive_messages(
        git_commit_checker: checker,
        fetch_tag_and_release_date: [Dependabot::GitTagWithDetail.new(tag: "v1", release_date: "2024-01-01")]
      )
    end

    it "joins dates without losing the original tag metadata or parsed versions" do
      expect(candidates.map(&:details)).to eq([latest_tag, older_tag])
      expect(candidates.first.details).to equal(latest_tag)
      expect(candidates.first.version).to equal(latest_tag.version)
      expect(candidates.map(&:release_date)).to eq([nil, "2024-01-01"])
      expect(latest_tag.to_h).to eq(
        tag: "v2",
        version: Dependabot::GithubActions::Version.new("2"),
        commit_sha: "latest-commit",
        tag_sha: "latest-tag"
      )
    end

    context "when versions compare equal at different precisions" do
      let(:latest_tag) do
        Dependabot::GitTagDetails.new(
          tag: "v1.0.0",
          version: Dependabot::GithubActions::Version.new("1.0.0")
        )
      end

      it "preserves the existing reverse-sorted tie ordering" do
        expect(candidates.map { |candidate| candidate.details.tag }).to eq(["v1.0.0", "v1"])
      end
    end

    context "when a versioned candidate has no parsed version" do
      let(:latest_tag) { Dependabot::GitTagDetails.new(tag: "v2") }

      it "rejects the candidate instead of silently excluding it" do
        expect { candidates }.to raise_error(TypeError, /v2.*version/)
      end
    end
  end

  describe "#fetch_tag_and_release_date" do
    subject(:fetch_tag_and_release_date) { fetcher.fetch_tag_and_release_date }

    let(:upload_pack_fixture) { "setup-node" }
    let(:git_tag_with_details) do
      [
        Dependabot::GitTagWithDetail.new(tag: "v1.0.0", release_date: "2024-01-01T00:00:00Z"),
        Dependabot::GitTagWithDetail.new(tag: "v2.0.0", release_date: "2024-02-01T00:00:00Z"),
        Dependabot::GitTagWithDetail.new(tag: "v3.0.0", release_date: "2024-03-01T00:00:00Z")
      ]
    end

    before do
      # Stub git_commit_checker to return mock tags with release dates
      mock_checker = instance_double(Dependabot::GitCommitChecker)

      # Also stub allowed_version_tags to include all our test tags
      allow(mock_checker).to receive_messages(
        refs_for_tag_with_detail: git_tag_with_details,
        allowed_version_tags: git_tag_with_details.map { |tag|
          double(name: tag.tag)
        }
      )
      allow(fetcher).to receive(:git_commit_checker).and_return(mock_checker)
    end

    it "returns array of GitTagWithDetail objects" do
      expect(fetch_tag_and_release_date).to be_an(Array)
      expect(fetch_tag_and_release_date.first).to be_a(Dependabot::GitTagWithDetail)
    end

    it "includes tag and release_date attributes with correct values" do
      results = fetch_tag_and_release_date
      expect(results).to(
        all(
          have_attributes(
            tag: an_instance_of(String),
            release_date: an_instance_of(String)
          )
        )
      )
      # Assert specific tag values
      tags = results.map(&:tag).sort
      expect(tags).to include("v1.0.0", "v2.0.0", "v3.0.0")
    end

    it "filters to only allowed version tags" do
      results = fetch_tag_and_release_date
      expect(results.map(&:tag)).not_to be_empty
      # All returned tags should be in the git_tag_with_details
      expected_tags = git_tag_with_details.map(&:tag)
      actual_tags = results.map(&:tag)
      expect(actual_tags).to match_array(expected_tags)
    end

    it "preserves release dates for each tag" do
      results = fetch_tag_and_release_date
      tag_date_map = results.to_h { |item| [item.tag, item.release_date] }

      git_tag_with_details.each do |git_tag|
        expect(tag_date_map[git_tag.tag]).to eq(git_tag.release_date)
      end
    end

    context "when git_commit_checker.refs_for_tag_with_detail fails" do
      before do
        mock_checker = instance_double(Dependabot::GitCommitChecker)
        allow(mock_checker).to receive(:allowed_version_tags).and_return([double(name: "v1.0.0")])
        allow(mock_checker).to receive(:refs_for_tag_with_detail)
          .and_raise(StandardError, "git error")
        allow(fetcher).to receive(:git_commit_checker).and_return(mock_checker)
      end

      it "handles error gracefully and returns empty array" do
        expect(fetch_tag_and_release_date).to eq([])
      end

      it "logs the error" do
        expect(Dependabot.logger).to receive(:error).with(/Error fetching tag and release date/)
        fetch_tag_and_release_date
      end
    end

    context "when no tags match allowed versions" do
      before do
        mock_checker = instance_double(Dependabot::GitCommitChecker)
        allow(mock_checker).to receive_messages(
          refs_for_tag_with_detail: [
            Dependabot::GitTagWithDetail.new(tag: "v999.0.0", release_date: "2099-01-01T00:00:00Z")
          ],
          allowed_version_tags: [double(name: "v1.0.0")]
        )
        allow(fetcher).to receive(:git_commit_checker).and_return(mock_checker)
      end

      it "returns empty array when no tags match allowed versions" do
        expect(fetch_tag_and_release_date).to eq([])
      end

      it "logs error when no release dates found for allowed tags" do
        expect(Dependabot.logger).to receive(:error)
          .with(/Error fetching tag and release date: unable to fetch for allowed tags/)
        fetch_tag_and_release_date
      end
    end
  end
end
