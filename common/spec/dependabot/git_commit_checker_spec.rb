# typed: false
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/git_commit_checker"

RSpec.describe Dependabot::GitCommitChecker do
  let(:git_metadata_fetcher) { instance_double(Dependabot::GitMetadataFetcher) }

  let(:checker) do
    described_class.new(
      dependency: dependency,
      credentials: credentials,
      ignored_versions: ignored_versions,
      raise_on_ignored: raise_on_ignored
    )
  end

  let(:dependency) do
    Dependabot::Dependency.new(
      name: "business",
      version: version,
      requirements: requirements,
      package_manager: "dummy"
    )
  end
  let(:ignored_versions) { [] }
  let(:raise_on_ignored) { false }

  let(:requirements) do
    [{ file: "Gemfile", requirement: ">= 0", groups: [], source: source }]
  end

  let(:source) do
    {
      type: "git",
      url: "https://github.com/gocardless/business",
      branch: "master",
      ref: "master"
    }
  end

  let(:version) { "df9f605d7111b6814fe493cf8f41de3f9f0978b2" }
  let(:credentials) do
    [{
      "type" => "git_source",
      "host" => "github.com",
      "username" => "x-access-token",
      "password" => "token"
    }, {
      "some" => "irrelevant credential"
    }]
  end

  describe "#git_dependency?" do
    subject { checker.git_dependency? }

    context "with a non-git dependency" do
      let(:source) { nil }

      it { is_expected.to be(false) }
    end

    context "with a non-git dependency that has multiple sources" do
      let(:requirements) do
        [
          {
            file: "package.json",
            requirement: "0.1.0",
            groups: ["dependencies"],
            source: { type: "registry", url: "https://registry.npmjs.org" }
          },
          {
            file: "package.json",
            requirement: "0.1.0",
            groups: ["devDependencies"],
            source: { type: "registry", url: "https://registry.yarnpkg.com" }
          }
        ]
      end

      it { is_expected.to be(false) }
    end

    context "with a git dependency" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: nil,
          ref: nil
        }
      end

      it { is_expected.to be(true) }

      context "when hosted on bitbucket" do
        let(:source) do
          {
            type: "git",
            url: "https://bitbucket.org/gocardless/business",
            branch: nil,
            ref: nil
          }
        end

        it { is_expected.to be(true) }
      end

      context "with multiple sources" do
        let(:requirements) do
          [
            { file: "Gemfile", requirement: ">= 0", groups: [], source: s1 },
            { file: "Gemfile", requirement: ">= 0", groups: [], source: s2 }
          ]
        end

        let(:s1) { source }

        context "when both are git, with the same URL" do
          let(:s2) do
            {
              type: "git",
              url: "https://github.com/gocardless/business",
              branch: nil,
              ref: nil
            }
          end

          it { is_expected.to be(true) }
        end

        context "with multiple source types" do
          let(:s2) { { type: "git", url: "https://github.com/dependabot/dependabot-core" } }

          it "raises a helpful error" do
            expect { checker.git_dependency? }
              .to raise_error(/Multiple sources!/)
          end
        end
      end
    end
  end

  describe "#dependency_source_details" do
    subject(:source_details) { checker.dependency_source_details }

    it "returns typed source details" do
      expect(source_details).to be_a(described_class::SourceDetails)
      expect(source_details).to have_attributes(
        type: "git",
        url: "https://github.com/gocardless/business",
        branch: "master",
        ref: "master"
      )
    end
  end

  describe "#branch_or_ref_in_release?" do
    subject(:branch_or_ref_in_release?) { checker.branch_or_ref_in_release?(Dependabot::Version.new("1.5.0")) }

    context "with a non-git dependency" do
      let(:source) { nil }

      specify { expect { branch_or_ref_in_release? }.to raise_error(/Not a git dependency!/) }
    end

    context "with a git dependency" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "df9f605"
        }
      end

      context "when the source code can't be found" do
        before do
          allow_any_instance_of(DummyPackageManager::MetadataFinder)
            .to receive(:look_up_source).and_return(nil)
        end

        it { is_expected.to be(false) }
      end

      context "with source code hosted on GitHub" do
        let(:repo_url) { "https://api.github.com/repos/gocardless/business" }
        let(:upload_pack_fixture) { "no_tags" }
        let(:service_pack_url) do
          "https://github.com/gocardless/business.git/info/refs" \
            "?service=git-upload-pack"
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

        context "when there are no tags on GitHub" do
          let(:upload_pack_fixture) { "no_tags" }

          it { is_expected.to be(false) }
        end

        context "when GitHub returns a 404" do
          let(:url) { "https://github.com/gocardless/business.git" }

          before do
            stub_request(:get, service_pack_url).to_return(status: 404)

            exit_status = double(success?: false)
            allow(Open3).to receive(:capture3).and_call_original
            allow(Open3).to receive(:capture3).with(anything, "git ls-remote #{url}").and_return(["", "", exit_status])
          end

          it { is_expected.to be(false) }
        end

        context "with tags on GitHub" do
          let(:upload_pack_fixture) { "business" }
          let(:comparison_url) { repo_url + "/compare/v1.5.0...df9f605" }

          before do
            stub_request(:get, comparison_url)
              .to_return(
                status: 200,
                body: comparison_response,
                headers: { "Content-Type" => "application/json" }
              )
          end

          context "when the specified reference is not in the release" do
            let(:comparison_response) do
              fixture("github", "commit_compare_diverged.json")
            end

            it { is_expected.to be(false) }
          end

          context "when the specified reference is included in the release" do
            let(:comparison_response) do
              fixture("github", "commit_compare_behind.json")
            end

            it { is_expected.to be(true) }

            context "when the fork is not on GitHub" do
              let(:source) do
                {
                  type: "git",
                  url: "https://bitbucket.org/gocardless/business",
                  branch: "master",
                  ref: "df9f605"
                }
              end

              it { is_expected.to be(true) }
            end

            context "when there is no github.com credential" do
              let(:credentials) do
                [{
                  "type" => "git_source",
                  "host" => "bitbucket.org",
                  "username" => "x-access-token",
                  "password" => "token"
                }]
              end

              it { is_expected.to be(true) }
            end
          end

          context "with an unpinned dependency" do
            let(:source) do
              {
                type: "git",
                url: "https://github.com/gocardless/business",
                branch: branch,
                ref: nil
              }
            end
            let(:branch) { "master" }
            let(:comparison_url) { repo_url + "/compare/v1.5.0...master" }
            let(:comparison_response) do
              fixture("github", "commit_compare_behind.json")
            end

            it { is_expected.to be(true) }

            context "when a source has no branch specified" do
              let(:branch) { nil }
              let(:comparison_url) { "unused" }
              let(:comparison_response) { "unused" }

              it { is_expected.to be(false) }
            end
          end
        end
      end

      context "with source code not hosted on GitHub" do
        before do
          allow_any_instance_of(DummyPackageManager::MetadataFinder)
            .to receive(:look_up_source)
            .and_return(Dependabot::Source.from_url(source_url))
          stub_request(:get, service_pack_url)
            .to_return(
              status: 200,
              body: fixture("git", "upload_packs", upload_pack_fixture),
              headers: {
                "content-type" => "application/x-git-upload-pack-advertisement"
              }
            )
        end

        let(:source_url) { "https://bitbucket.org/gocardless/business" }
        let(:upload_pack_fixture) { "business" }
        let(:service_pack_url) do
          "https://bitbucket.org/gocardless/business.git/info/refs" \
            "?service=git-upload-pack"
        end
        let(:bitbucket_url) do
          "https://api.bitbucket.org/2.0/repositories/" \
            "gocardless/business/commits/?exclude=v1.5.0&include=df9f605"
        end

        context "when not included in a release" do
          before do
            stub_request(:get, bitbucket_url)
              .to_return(
                status: 200,
                body: fixture("bitbucket", "business_compare_commits.json"),
                headers: { "Content-Type" => "application/json" }
              )
          end

          it { is_expected.to be(false) }
        end

        context "when bitbucket 404s" do
          before do
            stub_request(:get, bitbucket_url)
              .to_return(
                status: 404,
                body: { "type" => "error" }.to_json,
                headers: { "Content-Type" => "application/json" }
              )
          end

          it { is_expected.to be(false) }
        end

        context "when bitbucket 404s" do
          before do
            stub_request(:get, bitbucket_url)
              .to_return(
                status: 200,
                body: { "pagelen" => 30, "values" => [] }.to_json,
                headers: { "Content-Type" => "application/json" }
              )
          end

          it { is_expected.to be(true) }
        end

        context "when the source is GitLab" do
          let(:source_url) { "https://gitlab.com/gocardless/business" }
          let(:service_pack_url) do
            "https://gitlab.com/gocardless/business.git/info/refs" \
              "?service=git-upload-pack"
          end
          let(:comparison_commits) { [{}] }
          let(:compare_same_ref) { false }
          let(:comparison) do
            Gitlab::ObjectifiedHash.new(
              commits: comparison_commits,
              compare_same_ref: compare_same_ref
            )
          end
          let(:gitlab_client) do
            double("GitlabWithRetries", compare: comparison)
          end

          before do
            allow(Dependabot::Clients::GitlabWithRetries)
              .to receive(:for_gitlab_dot_com)
              .and_return(gitlab_client)
          end

          context "when the reference is behind the release" do
            let(:comparison_commits) { [] }

            it { is_expected.to be(true) }
          end

          context "when the reference is identical to the release" do
            let(:compare_same_ref) { true }

            it { is_expected.to be(true) }
          end

          context "when the reference is ahead of the release" do
            it { is_expected.to be(false) }
          end
        end
      end
    end
  end

  describe "#pinned?" do
    subject(:pinned) { checker.pinned? }

    let(:source) do
      {
        type: "git",
        url: "https://github.com/gocardless/business",
        branch: branch,
        ref: ref
      }
    end

    context "with a non-git dependency" do
      let(:source) { nil }

      specify { expect { pinned }.to raise_error(/Not a git dependency!/) }
    end

    context "with no branch or reference specified" do
      let(:ref) { nil }
      let(:branch) { nil }

      it { is_expected.to be(false) }
    end

    context "with no reference specified" do
      let(:ref) { nil }
      let(:branch) { "master" }

      it { is_expected.to be(false) }
    end

    context "with a reference that matches the branch" do
      let(:ref) { "master" }
      let(:branch) { "master" }

      it { is_expected.to be(false) }
    end

    context "with a reference that does not match the branch" do
      let(:ref) { "v1.0.0" }
      let(:branch) { "master" }

      it { is_expected.to be(true) }
    end

    context "with no branch specified" do
      let(:branch) { nil }

      context "when a reference matches the version" do
        let(:ref) { "df9f605" }

        it { is_expected.to be(true) }
      end

      context "when a reference that does not match the version" do
        let(:repo_url) { "https://github.com/gocardless/business.git" }

        before do
          stub_request(:get, repo_url + "/info/refs?service=git-upload-pack")
            .to_return(
              status: 200,
              body: fixture("git", "upload_packs", "manifesto"),
              headers: {
                "content-type" => "application/x-git-upload-pack-advertisement"
              }
            )
        end

        context "when a reference does not match any branch names" do
          let(:ref) { "my_ref" }

          it { is_expected.to be(true) }
        end

        context "when a reference matches a branch names" do
          let(:ref) { "master" }

          it { is_expected.to be(false) }
        end

        context "with a bitbucket source" do
          let(:source) do
            {
              type: "git",
              url: "https://bitbucket.org/gocardless/business",
              branch: branch,
              ref: ref
            }
          end
          let(:repo_url) { "https://bitbucket.org/gocardless/business.git" }

          let(:ref) { "my_ref" }

          it { is_expected.to be(true) }
        end

        context "when the source is unreachable" do
          before do
            git_url = "https://github.com/gocardless/business.git"
            stub_request(:get, git_url + "/info/refs?service=git-upload-pack")
              .to_return(status: 404)

            exit_status = double(success?: false)
            allow(Open3).to receive(:capture3).and_call_original
            allow(Open3).to receive(:capture3)
              .with(anything, "git ls-remote #{git_url}")
              .and_return(["", "", exit_status])
          end

          let(:ref) { "my_ref" }

          it "raises a helpful error" do
            expect { checker.head_commit_for_current_branch }
              .to raise_error(Dependabot::GitDependenciesNotReachable)
          end
        end

        context "when a source returns a timeout" do
          context "when the source is unknown" do
            let(:source) do
              {
                type: "git",
                url: "https://dodgyhost.com/gocardless/business",
                branch: "master",
                ref: "master"
              }
            end
            let(:ref) { "my_ref" }

            before do
              url = "https://dodgyhost.com/gocardless/business.git"
              stub_request(:get, url + "/info/refs?service=git-upload-pack")
                .to_raise(Excon::Error::Timeout)
            end

            it "raises a helpful error" do
              expect { checker.head_commit_for_current_branch }
                .to raise_error(Dependabot::GitDependenciesNotReachable)
            end
          end

          context "when the source is GitHub" do
            before do
              url = "https://github.com/gocardless/business.git"
              stub_request(:get, url + "/info/refs?service=git-upload-pack")
                .to_raise(Excon::Error::Timeout)
            end

            let(:ref) { "my_ref" }

            it "raises a generic error (that won't be misinterpreted)" do
              expect { checker.head_commit_for_current_branch }
                .to raise_error(Excon::Error::Timeout)
            end
          end
        end
      end
    end
  end

  describe "#head_commit_for_current_branch" do
    subject(:head_commit) { checker.head_commit_for_current_branch }

    context "with a pinned dependency" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "v1.0.0"
        }
      end

      let(:git_header) do
        { "content-type" => "application/x-git-upload-pack-advertisement" }
      end
      let(:auth_header) { "Basic eC1hY2Nlc3MtdG9rZW46dG9rZW4=" }

      let(:git_url) do
        "https://github.com/gocardless/business.git" \
          "/info/refs?service=git-upload-pack"
      end

      context "when the source can be reached just fine" do
        before do
          stub_request(:get, git_url)
            .with(headers: { "Authorization" => auth_header })
            .to_return(
              status: 200,
              body: fixture("git", "upload_packs", "business"),
              headers: git_header
            )
        end

        it { is_expected.to eq(dependency.version) }

        context "without a version" do
          let(:version) { nil }

          it { is_expected.to eq("df9f605d7111b6814fe493cf8f41de3f9f0978b2") }

          context "when there are no details of the current branch" do
            before { source.merge!(ref: "rando") }

            it { is_expected.to be_nil }
          end
        end
      end
    end

    context "with a non-pinned dependency" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "master"
        }
      end
      let(:git_header) do
        { "content-type" => "application/x-git-upload-pack-advertisement" }
      end
      let(:auth_header) { "Basic eC1hY2Nlc3MtdG9rZW46dG9rZW4=" }

      let(:git_url) do
        "https://github.com/gocardless/business.git" \
          "/info/refs?service=git-upload-pack"
      end

      context "when the source can be reached just fine" do
        before do
          stub_request(:get, git_url)
            .with(headers: { "Authorization" => auth_header })
            .to_return(
              status: 200,
              body: fixture("git", "upload_packs", "business"),
              headers: git_header
            )
        end

        it { is_expected.to eq("7bb4e41ce5164074a0920d5b5770d196b4d90104") }

        context "with no branch specified" do
          let(:source) do
            {
              type: "git",
              url: "https://github.com/gocardless/business",
              branch: nil,
              ref: nil
            }
          end

          it { is_expected.to eq("7bb4e41ce5164074a0920d5b5770d196b4d90104") }
        end

        context "with a symref specified" do
          before do
            stub_request(:get, git_url)
              .with(headers: { "Authorization" => auth_header })
              .to_return(
                status: 200,
                body: fixture("git", "upload_packs", "sym-linked"),
                headers: git_header
              )
          end

          it { is_expected.to eq("c01b0c78663a92f5cb7057cc92f910919f4085fc") }

          context "with no branch specified" do
            let(:source) do
              {
                type: "git",
                url: "https://github.com/gocardless/business",
                branch: nil,
                ref: nil
              }
            end

            it { is_expected.to eq("c01b0c78663a92f5cb7057cc92f910919f4085fc") }
          end
        end

        context "when the source is specified with an SSH URL" do
          before { source.merge!(url: "git@github.com:gocardless/business") }

          it { is_expected.to eq("7bb4e41ce5164074a0920d5b5770d196b4d90104") }
        end

        context "when the source is specified with a git URL" do
          before do
            source.merge!(url: "git://github.com/gocardless/business.git")
          end

          it { is_expected.to eq("7bb4e41ce5164074a0920d5b5770d196b4d90104") }
        end

        context "when there are no details of the current branch" do
          before { source.merge!(branch: "rando", ref: "rando") }

          it "raises a helpful error" do
            expect { checker.head_commit_for_current_branch }
              .to raise_error(Dependabot::GitDependencyReferenceNotFound)
          end
        end
      end

      context "when the result is 403" do
        let(:url) { "https://github.com/gocardless/business.git" }

        before do
          stub_request(:get, git_url)
            .with(headers: { "Authorization" => auth_header })
            .to_return(status: 403)

          exit_status = double(success?: false)
          allow(Open3).to receive(:capture3).and_call_original
          allow(Open3).to receive(:capture3).with(anything, "git ls-remote #{url}").and_return(["", "", exit_status])
        end

        it "raises a helpful error" do
          expect { checker.head_commit_for_current_branch }
            .to raise_error(Dependabot::GitDependenciesNotReachable)
        end
      end

      context "with a bitbucket source" do
        let(:source) do
          {
            type: "git",
            url: "https://bitbucket.org/gocardless/business",
            branch: "master",
            ref: "master"
          }
        end
        let(:git_url) do
          "https://bitbucket.org/gocardless/business.git" \
            "/info/refs?service=git-upload-pack"
        end

        context "when the URL needs credentials to succeed" do
          before do
            stub_request(:get, git_url).to_return(status: 403)
            stub_request(:get, git_url)
              .with(headers: { "Authorization" => auth_header })
              .to_return(
                status: 200,
                body: fixture("git", "upload_packs", "business"),
                headers: git_header
              )
          end

          context "when the URL doesn't have the credentials" do
            it "raises a helpful error" do
              expect { checker.head_commit_for_current_branch }
                .to raise_error(Dependabot::GitDependenciesNotReachable)
            end
          end

          context "when the url has the credentials" do
            let(:credentials) do
              [{
                "type" => "git_source",
                "host" => "bitbucket.org",
                "username" => "x-access-token",
                "password" => "token"
              }]
            end

            it { is_expected.to eq("7bb4e41ce5164074a0920d5b5770d196b4d90104") }

            context "when the credentials are already encoded in the URL" do
              let(:source) do
                {
                  type: "git",
                  url: "https://x-access-token:token@bitbucket.org/gocardless/" \
                       "business",
                  branch: "master",
                  ref: "master"
                }
              end

              it do
                expect(head_commit).to eq("7bb4e41ce5164074a0920d5b5770d196b4d90104")
              end
            end
          end
        end
      end
    end
  end

  describe "#pinned_ref_looks_like_version?" do
    subject { checker.pinned_ref_looks_like_version? }

    context "with a non-pinned dependency" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "master"
        }
      end

      it { is_expected.to be(false) }
    end

    context "with a version pin" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "v1.0.0"
        }
      end

      it { is_expected.to be(true) }

      context "when including a hyphen" do
        let(:source) do
          {
            type: "git",
            url: "https://github.com/gocardless/business",
            branch: "master",
            ref: "v1.0.0-pre"
          }
        end

        it { is_expected.to be(true) }
      end

      context "when the source reference is just v1" do
        let(:source) do
          {
            type: "git",
            url: "https://github.com/gocardless/business",
            branch: "master",
            ref: "v1"
          }
        end

        it { is_expected.to be(true) }
      end

      context "when the source reference uses compact CalVer" do
        let(:source) do
          {
            type: "git",
            url: "https://github.com/gocardless/business",
            branch: "master",
            ref: "20260408"
          }
        end

        it { is_expected.to be(true) }
      end
    end

    context "with a non-version pin" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "1a21311"
        }
      end

      it { is_expected.to be(false) }

      context "when the pin looks like invalid compact CalVer" do
        let(:source) do
          {
            type: "git",
            url: "https://github.com/gocardless/business",
            branch: "master",
            ref: "20261399"
          }
        end

        it { is_expected.to be(false) }
      end
    end

    context "with no ref" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: nil
        }
      end

      it { is_expected.to be(false) }
    end
  end

  describe "#pinned_ref_looks_like_commit_sha?" do
    subject { checker.pinned_ref_looks_like_commit_sha? }

    context "with a non-pinned dependency" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "master"
        }
      end

      it { is_expected.to be(false) }
    end

    context "with a version pin" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "v1.0.0"
        }
      end

      it { is_expected.to be(false) }
    end

    context "with a git commit pin" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "1a21311"
        }
      end
      let(:upload_pack_fixture) { "monolog" }

      let(:repo_url) { "https://github.com/gocardless/business.git" }
      let(:service_pack_url) { repo_url + "/info/refs?service=git-upload-pack" }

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

      it { is_expected.to be(true) }

      context "when the ref matches a tag" do
        let(:source) do
          {
            type: "git",
            url: "https://github.com/gocardless/business",
            branch: "master",
            ref: "aaaaaaaa"
          }
        end

        it { is_expected.to be(false) }
      end
    end

    context "with no ref" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: nil
        }
      end

      it { is_expected.to be(false) }
    end
  end

  describe "#head_commit_for_local_branch" do
    subject { checker.head_commit_for_local_branch("example") }

    let(:tip_of_example) { "303b8a83c87d5c6d749926cf02620465a5dcd0f2" }
    let(:upload_pack_fixture) { "monolog" }

    let(:repo_url) { "https://github.com/gocardless/business.git" }
    let(:service_pack_url) { repo_url + "/info/refs?service=git-upload-pack" }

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

    it { is_expected.to eq(tip_of_example) }
  end

  describe "#local_tag_for_latest_version" do
    subject(:local_tag_for_latest_version) { checker.local_tag_for_latest_version }

    let(:repo_url) { "https://github.com/gocardless/business.git" }
    let(:upload_pack_fixture) { "no_tags" }
    let(:service_pack_url) { repo_url + "/info/refs?service=git-upload-pack" }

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

    context "with no tags on GitHub" do
      it { is_expected.to be_nil }
    end

    context "when GitHub returns a 404" do
      let(:url) { "https://github.com/gocardless/business.git" }

      before do
        stub_request(:get, service_pack_url).to_return(status: 404)

        exit_status = double(success?: false)
        allow(Open3).to receive(:capture3).and_call_original
        allow(Open3).to receive(:capture3).with(anything, "git ls-remote #{url}").and_return(["", "", exit_status])
      end

      it "raises a helpful error" do
        expect { checker.local_tag_for_latest_version }
          .to raise_error(Dependabot::GitDependenciesNotReachable)
      end
    end

    context "with tags on GitHub" do
      context "when there are no version tags" do
        let(:upload_pack_fixture) { "no_versions" }

        it { is_expected.to be_nil }
      end

      context "with version tags" do
        let(:upload_pack_fixture) { "business" }

        its(:tag) { is_expected.to eq("v1.13.0") }

        its(:commit_sha) do
          is_expected.to eq("7bb4e41ce5164074a0920d5b5770d196b4d90104")
        end

        its(:tag_sha) do
          is_expected.to eq("37f41032a0f191507903ebbae8a5c0cb945d7585")
        end

        context "when the package is not on the registry" do
          let(:metadata_finder) { instance_double(DummyPackageManager::MetadataFinder, source_url: nil) }

          before do
            allow(DummyPackageManager::MetadataFinder).to receive(:new).and_return(metadata_finder)
          end

          it "looks up the registry source once rather than once per tag" do
            checker.local_tag_for_latest_version
            expect(checker.local_tag_for_latest_version.tag).to eq("v1.13.0")
            expect(metadata_finder).to have_received(:source_url).once
          end
        end

        context "when the version class rejects a tag that matches the version pattern" do
          # Mirrors a tag such as `v1.2.2-python38`: VERSION_REGEX accepts it,
          # but PEP 440 does not, so Python's version class raises on it.
          let(:strict_version_class) do
            Class.new(DummyPackageManager::Version) do
              def self.correct?(version)
                return false if remove_leading_v(version).to_s == "1.13.0"

                super
              end

              def initialize(version)
                if DummyPackageManager::Version.remove_leading_v(version).to_s == "1.13.0"
                  raise Dependabot::BadRequirementError, "Malformed version string - #{version}"
                end

                super
              end
            end
          end

          before do
            allow(dependency).to receive(:version_class).and_return(strict_version_class)
          end

          its(:tag) { is_expected.to eq("v1.11.1") }
        end

        context "when the latest tag is a GitHub pre-release and the registry does not list the dependency" do
          before do
            allow(checker).to receive(:listing_source_url).and_return(nil)
            stub_request(:get, "https://api.github.com/repos/gocardless/business/releases?per_page=100")
              .with(headers: { "Authorization" => "token token" })
              .to_return(
                status: 200,
                body: [{ tag_name: "v1.13.0", prerelease: true, draft: false }].to_json,
                headers: { "Content-Type" => "application/json" }
              )
          end

          its([:tag]) { is_expected.to eq("v1.11.1") }

          it "asks the registry for the source URL only once" do
            local_tag_for_latest_version

            expect(checker).to have_received(:listing_source_url).once
          end
        end

        context "when the registry lists the dependency under a different repository than the git source" do
          let(:repo_url) { "https://github.com/someone/business-fork.git" }
          let(:source) do
            {
              type: "git",
              url: "https://github.com/someone/business-fork",
              branch: "master",
              ref: "master"
            }
          end

          before do
            stub_request(:get, "https://api.github.com/repos/gocardless/business/releases?per_page=100")
              .with(headers: { "Authorization" => "token token" })
              .to_return(
                status: 200,
                body: [{ tag_name: "v1.13.0", prerelease: true, draft: false }].to_json,
                headers: { "Content-Type" => "application/json" }
              )
          end

          its([:tag]) { is_expected.to eq("v1.11.1") }
        end

        context "when the git source is on an unknown host and the registry does not list the dependency" do
          let(:repo_url) { "https://git.example.com/gocardless/business.git" }
          let(:source) do
            {
              type: "git",
              url: "https://git.example.com/gocardless/business",
              branch: "master",
              ref: "master"
            }
          end

          before do
            allow(checker).to receive(:listing_source_url).and_return(nil)
            stub_request(:get, "https://git.example.com/status").to_return(status: 500)
          end

          its([:tag]) { is_expected.to eq("v1.13.0") }

          it "checks whether the host is GHES only once" do
            local_tag_for_latest_version

            expect(WebMock).to have_requested(:get, "https://git.example.com/status").once
          end
        end

        context "when there is a pre-release latest version" do
          let(:upload_pack_fixture) { "k8s-apiextensions-apiserver" }

          its(:tag) { is_expected.to eq("kubernetes-1.11.2") }

          context "when using a pre-release" do
            let(:source) do
              {
                type: "git",
                url: "https://github.com/gocardless/business",
                branch: "master",
                ref: "kubernetes-1.11.3-beta.0"
              }
            end

            its(:tag) { is_expected.to eq("kubernetes-1.13.0-alpha.0") }
          end
        end

        context "when dealing with a monorepo using prefixed tags" do
          let(:upload_pack_fixture) { "gatsby" }
          let(:source) do
            {
              type: "git",
              url: "https://github.com/gocardless/business",
              branch: "master",
              ref: "gatsby-transformer-sqip@2.0.39"
            }
          end

          before do
            stub_request(:get, "https://api.github.com/repos/gocardless/business/releases?per_page=100")
              .with(headers: { "Authorization" => "token token" })
              .to_return(
                status: 200,
                body: [].to_json,
                headers: { "Content-Type" => "application/json" }
              )
          end

          its(:tag) { is_expected.to eq("gatsby-transformer-sqip@2.0.40") }
        end

        context "when raise_on_ignored is enabled and later versions are allowed" do
          let(:raise_on_ignored) { true }

          it "doesn't raise an error" do
            expect { local_tag_for_latest_version }.not_to raise_error
          end
        end

        context "when already on the latest version" do
          let(:version) { "1.13.0" }

          its(:tag) { is_expected.to eq("v1.13.0") }

          context "when raise_on_ignored is enabled" do
            let(:raise_on_ignored) { true }

            it "doesn't raise an error" do
              expect { local_tag_for_latest_version }.not_to raise_error
            end
          end
        end

        context "when all later versions are ignored" do
          let(:version) { "1.0.0" }
          let(:ignored_versions) { ["> 1.0.0"] }

          its(:tag) { is_expected.to eq("v1.0.0") }

          context "when raise_on_ignored is enabled" do
            let(:raise_on_ignored) { true }

            it "raises an error" do
              expect { local_tag_for_latest_version }.to raise_error(Dependabot::AllVersionsIgnored)
            end
          end
        end

        context "when an ignore condition is present" do
          let(:ignored_versions) { [">= 1.12.0"] }

          its(:tag) { is_expected.to eq("v1.11.1") }
        end

        context "when there are multiple ignore conditions" do
          let(:ignored_versions) { [">= 1.11.2, < 1.12.0"] }

          its(:tag) { is_expected.to eq("v1.13.0") }
        end

        context "when all versions are ignored" do
          let(:ignored_versions) { [">= 0"] }

          it "returns nil" do
            expect(local_tag_for_latest_version).to be_nil
          end

          context "when raise_on_ignored is enabled" do
            let(:raise_on_ignored) { true }

            it "raises an error" do
              expect { local_tag_for_latest_version }.to raise_error(Dependabot::AllVersionsIgnored)
            end
          end
        end

        context "when a ref prefixed with tags/" do
          let(:source) do
            {
              type: "git",
              url: "https://github.com/gocardless/business",
              branch: "master",
              ref: "tags/1.2.0"
            }
          end

          its(:tag) { is_expected.to eq("tags/v1.13.0") }
        end
      end

      # Repos with mixed version schemes (semver and date-based tags) should only
      # match tags with the same versioning scheme.
      context "when repo has mixed version schemes (semver and date-based tags)" do
        let(:repo_url) { "https://github.com/norwoodj/helm-docs.git" }
        let(:upload_pack_fixture) { "helm-docs" }
        let(:source) do
          {
            type: "git",
            url: "https://github.com/norwoodj/helm-docs",
            branch: "master",
            ref: "v1.14.2"
          }
        end

        it "only considers tags with matching prefix (excludes date-based tags)" do
          expect(local_tag_for_latest_version.tag).to eq("v1.14.2")
        end
      end
    end
  end

  describe "#allowed_version_tags_with_release_dates" do
    subject(:releases) { checker.allowed_version_tags_with_release_dates }

    let(:repo_url) { "https://github.com/gocardless/business.git" }
    let(:service_pack_url) { repo_url + "/info/refs?service=git-upload-pack" }
    let(:upload_pack_fixture) { "business" }

    before do
      stub_request(:get, service_pack_url)
        .to_return(
          status: 200,
          body: fixture("git", "upload_packs", upload_pack_fixture),
          headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
        )

      allow(checker).to receive(:refs_for_tag_with_detail).and_return(
        [
          Dependabot::GitTagWithDetail.new(tag: "v1.11.1", release_date: "2018-01-02"),
          Dependabot::GitTagWithDetail.new(tag: "v1.13.0", release_date: "2018-03-04")
        ]
      )
    end

    it "returns a PackageRelease for each allowed version tag, paired with its release date" do
      latest = releases.max_by(&:version)

      expect(latest.tag).to eq("v1.13.0")
      expect(latest.version).to eq(Dependabot::Version.new("1.13.0"))
      expect(latest.released_at).to eq(Time.parse("2018-03-04"))
    end

    it "leaves released_at nil for tags without a known release date" do
      release = releases.find { |r| r.tag == "v1.0.0" }

      expect(release.released_at).to be_nil
    end
  end

  describe "#local_tag_for_pinned_version_ref" do
    subject(:local_tag_for_pinned_version_ref) { checker.local_tag_for_pinned_version_ref }

    let(:repo_url) { "https://github.com/gocardless/business.git" }
    let(:upload_pack_fixture) { "business" }
    let(:service_pack_url) { repo_url + "/info/refs?service=git-upload-pack" }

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

    context "when the dependency is pinned to a ref that looks like a version" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "v1.0.0"
        }
      end

      it "returns the latest version tag" do
        expect(local_tag_for_pinned_version_ref.tag).to eq("v1.13.0")
      end
    end

    context "when the dependency is not pinned to a version (e.g. branch-pinned)" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "master"
        }
      end

      it "returns nil without resolving a tag" do
        expect(local_tag_for_pinned_version_ref).to be_nil
      end
    end
  end

  describe "#local_tag_for_latest_version with cooldown options" do
    subject(:latest_tag) { checker.local_tag_for_latest_version(cooldown_options) }

    let(:repo_url) { "https://github.com/gocardless/business.git" }
    let(:service_pack_url) { repo_url + "/info/refs?service=git-upload-pack" }
    let(:upload_pack_fixture) { "business" }
    let(:cooldown_options) { nil }

    before do
      stub_request(:get, service_pack_url)
        .to_return(
          status: 200,
          body: fixture("git", "upload_packs", upload_pack_fixture),
          headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
        )
    end

    context "when no cooldown options are configured (e.g. security updates)" do
      let(:cooldown_options) { nil }

      it "returns the latest version tag without consulting release dates" do
        expect(checker).not_to receive(:refs_for_tag_with_detail)
        expect(latest_tag.tag).to eq("v1.13.0")
      end
    end

    context "when cooldown options are configured" do
      let(:cooldown_options) do
        Dependabot::Package::ReleaseCooldownOptions.new(default_days: 90)
      end

      before do
        allow(checker).to receive(:refs_for_tag_with_detail).and_return(refs_with_detail)
      end

      context "when the latest tag is still within its cooldown window" do
        let(:refs_with_detail) do
          [
            Dependabot::GitTagWithDetail.new(tag: "v1.11.1", release_date: "2018-01-02"),
            Dependabot::GitTagWithDetail.new(tag: "v1.13.0", release_date: Time.now.strftime("%Y-%m-%d"))
          ]
        end

        it "skips the cooled-down tag and returns the next newest allowed tag" do
          expect(latest_tag.tag).to eq("v1.11.1")
        end
      end

      context "when all candidate tags are within their cooldown window" do
        let(:refs_with_detail) do
          checker.allowed_version_tags.map do |tag|
            Dependabot::GitTagWithDetail.new(tag: tag.name, release_date: Time.now.strftime("%Y-%m-%d"))
          end
        end

        it "returns nil so no update is made" do
          expect(latest_tag).to be_nil
        end
      end

      context "when no tags are within their cooldown window" do
        let(:refs_with_detail) do
          [
            Dependabot::GitTagWithDetail.new(tag: "v1.11.1", release_date: "2018-01-02"),
            Dependabot::GitTagWithDetail.new(tag: "v1.13.0", release_date: "2018-03-04")
          ]
        end

        it "returns the latest version tag" do
          expect(latest_tag.tag).to eq("v1.13.0")
        end
      end

      context "when a GitHub Release publish date is available" do
        let(:refs_with_detail) do
          [
            Dependabot::GitTagWithDetail.new(tag: "v1.11.1", release_date: "2018-01-02"),
            Dependabot::GitTagWithDetail.new(tag: "v1.13.0", release_date: "2018-03-04")
          ]
        end

        before do
          github_release = Struct.new(:tag_name, :published_at)
                                 .new("v1.13.0", Time.now)
          allow(checker).to receive(:cached_github_releases).and_return([github_release])
        end

        it "prefers the release publish date over the tag creation date" do
          expect(latest_tag.tag).to eq("v1.11.1")
        end
      end

      context "when the dependency is excluded from cooldown" do
        let(:cooldown_options) do
          Dependabot::Package::ReleaseCooldownOptions.new(default_days: 90, exclude: ["business"])
        end
        let(:refs_with_detail) do
          [
            Dependabot::GitTagWithDetail.new(tag: "v1.13.0", release_date: Time.now.strftime("%Y-%m-%d"))
          ]
        end

        it "ignores cooldown and returns the latest version tag" do
          expect(latest_tag.tag).to eq("v1.13.0")
        end
      end
    end
  end

  describe "#local_ref_for_latest_version_matching_existing_precision" do
    subject { checker.local_ref_for_latest_version_matching_existing_precision }

    let(:repo_url) { "https://github.com/gocardless/business.git" }
    let(:service_pack_url) { repo_url + "/info/refs?service=git-upload-pack" }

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

    context "with no tags, nor version branches" do
      let(:upload_pack_fixture) { "no_tags" }

      it { is_expected.to be_nil }
    end

    context "with no version tags nor version branches" do
      let(:upload_pack_fixture) { "no_versions" }

      it { is_expected.to be_nil }
    end

    context "with version tags, and some version branches not matching pinned schema" do
      let(:upload_pack_fixture) { "actions-checkout" }
      let(:version) { "1.1.1" }

      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "v#{version}"
        }
      end

      let(:latest_patch) do
        {
          commit_sha: "5a4ac9002d0be2fb38bd78e4b4dbde5606d7042f",
          tag: "v2.3.4",
          tag_sha: anything,
          version: anything
        }
      end

      it { is_expected.to have_attributes(latest_patch) }
    end

    context "with a version branch higher than the latest version tag, and pinned to the commit sha of a version tag" do
      let(:upload_pack_fixture) { "actions-checkout-2022-12-01" }
      let(:version) { "1.1.0" }

      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "0b496e91ec7ae4428c3ed2eeb4c3a40df431f2cc"
        }
      end

      let(:latest_patch) do
        {
          commit_sha: "93ea575cb5d8a053eaa0ac8fa3b40d7e05a33cc8",
          tag: "v3.1.0",
          tag_sha: anything,
          version: anything
        }
      end

      it { is_expected.to have_attributes(latest_patch) }
    end

    context "with tags for minor versions and branches for major versions" do
      let(:upload_pack_fixture) { "run-vcpkg" }

      context "when pinned to a major" do
        let(:version) { "7" }

        let(:latest_major_branch) do
          {
            commit_sha: "831e6cd560cc8688a4967c5766e4215afbd196d9",
            tag: "v10",
            tag_sha: anything,
            version: anything
          }
        end

        it { is_expected.to have_attributes(latest_major_branch) }
      end

      context "when pinned to a minor" do
        let(:version) { "7.0" }

        let(:latest_minor_tag) do
          {
            commit_sha: "831e6cd560cc8688a4967c5766e4215afbd196d9",
            tag: "v10.6",
            tag_sha: anything,
            version: anything
          }
        end

        it { is_expected.to have_attributes(latest_minor_tag) }
      end

      context "when pinned to a patch" do
        let(:version) { "7.0.0" }

        let(:latest_minor_tag) do
          {
            commit_sha: "831e6cd560cc8688a4967c5766e4215afbd196d9",
            tag: "v10.6",
            tag_sha: anything,
            version: anything
          }
        end

        it { is_expected.to be_nil }
      end
    end

    context "with compact CalVer tags pinned to compact CalVer" do
      let(:upload_pack_fixture) { "no_tags" }
      let(:version) { "20260408" }

      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: version
        }
      end

      let(:compact_calver_refs) do
        [
          Dependabot::GitRef.new(
            name: "20260408",
            ref_sha: "a" * 40,
            commit_sha: "a" * 40,
            ref_type: Dependabot::RefType::Tag
          ),
          Dependabot::GitRef.new(
            name: "20260409",
            ref_sha: "b" * 40,
            commit_sha: "b" * 40,
            ref_type: Dependabot::RefType::Tag
          ),
          Dependabot::GitRef.new(
            name: "20260410",
            ref_sha: "c" * 40,
            commit_sha: "c" * 40,
            ref_type: Dependabot::RefType::Tag
          ),
          Dependabot::GitRef.new(
            name: "2026.04.11",
            ref_sha: "d" * 40,
            commit_sha: "d" * 40,
            ref_type: Dependabot::RefType::Tag
          )
        ]
      end

      let(:latest_compact_calver) do
        {
          commit_sha: "c" * 40,
          tag: "20260410",
          tag_sha: "c" * 40,
          version: anything
        }
      end

      before do
        allow(checker).to receive_messages(
          local_tag_for_pinned_sha: nil,
          local_refs: compact_calver_refs
        )
      end

      it { is_expected.to have_attributes(latest_compact_calver) }
    end
  end

  describe "#local_ref_for_latest_version_lower_precision" do
    subject { checker.local_ref_for_latest_version_lower_precision }

    let(:repo_url) { "https://github.com/gocardless/business.git" }
    let(:service_pack_url) { repo_url + "/info/refs?service=git-upload-pack" }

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

    context "with no tags, nor version branches" do
      let(:upload_pack_fixture) { "no_tags" }

      it { is_expected.to be_nil }
    end

    context "with no version tags nor version branches" do
      let(:upload_pack_fixture) { "no_versions" }

      it { is_expected.to be_nil }
    end

    context "with version tags, and some version branches not matching pinned schema" do
      let(:upload_pack_fixture) { "actions-checkout" }
      let(:version) { "1.1.1" }

      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "v#{version}"
        }
      end

      let(:latest_patch) do
        {
          commit_sha: "5a4ac9002d0be2fb38bd78e4b4dbde5606d7042f",
          tag: "v2.3.4",
          tag_sha: anything,
          version: anything
        }
      end

      it { is_expected.to have_attributes(latest_patch) }
    end

    context "with a version branch higher than the latest version tag, and pinned to the commit sha of a version tag" do
      let(:upload_pack_fixture) { "actions-checkout-2022-12-01" }
      let(:version) { "1.1.0" }

      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "0b496e91ec7ae4428c3ed2eeb4c3a40df431f2cc"
        }
      end

      let(:latest_patch) do
        {
          commit_sha: "93ea575cb5d8a053eaa0ac8fa3b40d7e05a33cc8",
          tag: "v3.1.0",
          tag_sha: anything,
          version: anything
        }
      end

      it { is_expected.to have_attributes(latest_patch) }
    end

    context "with tags for minor versions and branches for major versions" do
      let(:upload_pack_fixture) { "run-vcpkg" }

      context "when pinned to a major" do
        let(:version) { "7" }

        let(:latest_major_branch) do
          {
            commit_sha: "831e6cd560cc8688a4967c5766e4215afbd196d9",
            tag: "v10",
            tag_sha: anything,
            version: anything
          }
        end

        it { is_expected.to have_attributes(latest_major_branch) }
      end

      context "when pinned to a minor" do
        let(:version) { "7.0" }

        let(:latest_minor_tag) do
          {
            commit_sha: "831e6cd560cc8688a4967c5766e4215afbd196d9",
            tag: "v10.6",
            tag_sha: anything,
            version: anything
          }
        end

        it { is_expected.to have_attributes(latest_minor_tag) }
      end

      context "when pinned to a patch" do
        let(:version) { "7.0.0" }

        let(:latest_minor_tag) do
          {
            commit_sha: "831e6cd560cc8688a4967c5766e4215afbd196d9",
            tag: "v10.6",
            tag_sha: anything,
            version: anything
          }
        end

        it { is_expected.to have_attributes(latest_minor_tag) }
      end
    end
  end

  describe "#all_version_tags" do
    subject(:all_version_tags) { checker.all_version_tags }

    let(:repo_url) { "https://github.com/gocardless/business.git" }
    let(:upload_pack_fixture) { "gatsby" }
    let(:service_pack_url) { repo_url + "/info/refs?service=git-upload-pack" }
    let(:releases_url) { "https://api.github.com/repos/gocardless/business/releases?per_page=100" }

    before do
      stub_request(:get, service_pack_url)
        .to_return(
          status: 200,
          body: fixture("git", "upload_packs", upload_pack_fixture),
          headers: {
            "content-type" => "application/x-git-upload-pack-advertisement"
          }
        )
      stub_request(:get, releases_url)
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: [].to_json,
          headers: { "Content-Type" => "application/json" }
        )
    end

    context "when pinned to a commit SHA in a monorepo with multiple tag prefixes" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
        }
      end

      it "returns all version tags without prefix filtering" do
        tag_names = all_version_tags.map(&:name)
        # Should include tags from ALL prefixes since it doesn't filter by prefix
        expect(tag_names).to include("0.2.0")
        expect(tag_names).to include("gatsby-transformer-sqip@2.0.39")
        expect(tag_names).to include("gatsby-transformer-sqip@2.0.40")
        expect(WebMock).to have_requested(:get, releases_url)
          .with(headers: { "Authorization" => "token token" })
          .once
      end

      it "includes more tags than allowed_version_tags when SHA doesn't match a tag" do
        # allowed_version_tags would filter by prefix based on local_tag_for_pinned_sha
        # which returns nil for an unknown SHA, allowing all tags or filtering by wrong prefix
        # all_version_tags should consistently return all version tags
        expect(all_version_tags.length).to be >= checker.allowed_version_tags.length
      end
    end

    context "when pinned to a version-looking ref in a monorepo" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "gatsby-transformer-sqip@2.0.39"
        }
      end

      it "returns all version tags without prefix filtering" do
        tag_names = all_version_tags.map(&:name)
        expect(tag_names).to include("0.2.0")
        expect(tag_names).to include("gatsby-transformer-sqip@2.0.39")
        expect(tag_names).to include("gatsby-transformer-sqip@2.0.40")
      end

      it "returns more tags than allowed_version_tags (which filters by prefix)" do
        expect(all_version_tags.length).to be > checker.allowed_version_tags.length
      end
    end

    context "with ignored versions" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
        }
      end
      let(:ignored_versions) { [">= 2.0.40"] }

      it "excludes ignored versions but keeps all prefixes" do
        tag_names = all_version_tags.map(&:name)
        # Should still include tags from all prefixes
        expect(tag_names).to include("0.2.0")
        expect(tag_names).to include("gatsby-transformer-sqip@2.0.39")
        # But filter out ignored versions
        expect(tag_names).not_to include("gatsby-transformer-sqip@2.0.40")
      end
    end
  end

  describe "#local_tag_for_pinned_sha" do
    subject { checker.local_tag_for_pinned_sha }

    context "with a git commit pin" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/actions/checkout",
          branch: "main",
          ref: source_commit
        }
      end
      let(:upload_pack_fixture) { "actions-checkout" }

      let(:repo_url) { "https://github.com/actions/checkout.git" }
      let(:service_pack_url) { repo_url + "/info/refs?service=git-upload-pack" }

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

      context "when the source commit is a tag" do
        let(:source_commit) { "a81bbbf8298c0fa03ea29cdc473d45769f953675" }

        it "caches the matching tag" do
          expect(checker.local_tag_for_pinned_sha).to eq("v2.3.3")
          expect(checker.local_tag_for_pinned_sha).to eq("v2.3.3")
        end
      end

      context "when the source commit is not a tag" do
        let(:source_commit) { "25a956c84d5dd820d28caab9f86b8d183aeeff3d" }

        it { is_expected.to be_nil }
      end

      context "when using an invalid tag" do
        let(:source_commit) { "18217bbd6de24e775799c3d99058f167ad168624" }

        it { is_expected.to be_nil }
      end

      context "when the source commit is not found" do
        let(:source_commit) { "f0987d27b23cb3fd0e97eb7908c1a27df5bf8329" }

        it { is_expected.to be_nil }
      end

      context "when there are multiple tags" do
        let(:source_commit) { "5a4ac9002d0be2fb38bd78e4b4dbde5606d7042f" }

        it { is_expected.to eq("v2.3.4") }
      end
    end

    context "when the source commit has no matching tag" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/actions/checkout",
          branch: "main",
          ref: "25a956c84d5dd820d28caab9f86b8d183aeeff3d"
        }
      end
      let(:git_metadata_fetcher) do
        instance_double(
          Dependabot::GitMetadataFetcher,
          head_commit_for_ref: nil,
          tags_for_upload_pack: []
        )
      end
      let(:checker_with_metadata_fetcher) do
        described_class.new(
          dependency: dependency,
          credentials: credentials,
          ignored_versions: ignored_versions,
          raise_on_ignored: raise_on_ignored,
          git_metadata_fetcher: git_metadata_fetcher
        )
      end

      it "caches the missing tag" do
        expect(checker_with_metadata_fetcher.local_tag_for_pinned_sha).to be_nil
        expect(checker_with_metadata_fetcher.local_tag_for_pinned_sha).to be_nil
        expect(git_metadata_fetcher).to have_received(:tags_for_upload_pack).once
      end
    end
  end

  describe "#most_specific_tag_equivalent_to_pinned_ref" do
    subject { checker.most_specific_tag_equivalent_to_pinned_ref }

    let(:source) do
      {
        type: "git",
        url: "https://github.com/actions/checkout",
        branch: "main",
        ref: source_ref
      }
    end
    let(:upload_pack_fixture) { "actions-checkout-moving-v2" }

    let(:repo_url) { "https://github.com/actions/checkout.git" }
    let(:service_pack_url) { repo_url + "/info/refs?service=git-upload-pack" }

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

    context "when moving major tag" do
      let(:source_ref) { "v2" }

      it { is_expected.to eq("v2.3.4") }
    end

    context "when using a fixed patch tag" do
      let(:source_ref) { "v2.3.4" }

      it { is_expected.to eq("v2.3.4") }
    end
  end

  describe "#git_repo_reachable?" do
    subject { checker.git_repo_reachable? }

    let(:source) do
      {
        type: "git",
        url: "https://github.com/gocardless/business",
        branch: "master",
        ref: "master"
      }
    end
    let(:git_header) do
      { "content-type" => "application/x-git-upload-pack-advertisement" }
    end
    let(:auth_header) { "Basic eC1hY2Nlc3MtdG9rZW46dG9rZW4=" }

    let(:git_url) do
      "https://github.com/gocardless/business.git" \
        "/info/refs?service=git-upload-pack"
    end

    context "when the source can be reached just fine" do
      before do
        stub_request(:get, git_url)
          .with(headers: { "Authorization" => auth_header })
          .to_return(
            status: 200,
            body: fixture("git", "upload_packs", "business"),
            headers: git_header
          )
      end

      it { is_expected.to be(true) }
    end

    context "when the results is 403" do
      let(:url) { "https://github.com/gocardless/business.git" }

      before do
        stub_request(:get, git_url)
          .with(headers: { "Authorization" => auth_header })
          .to_return(status: 403)

        exit_status = double(success?: false)
        allow(Open3).to receive(:capture3).and_call_original
        allow(Open3).to receive(:capture3).with(anything, "git ls-remote #{url}").and_return(["", "", exit_status])
      end

      it { is_expected.to be(false) }
    end
  end

  describe "#refs_for_tag_with_details" do
    context "when the metadata fetcher returns valid tag release dates" do
      let(:git_tag_with_detail) do
        [
          Dependabot::GitTagWithDetail.new(tag: "v1.0.0", release_date: "2023-01-01"),
          Dependabot::GitTagWithDetail.new(tag: "v1.1.0", release_date: "2023-02-01")
        ]
      end

      before do
        allow(checker).to receive(:local_repo_git_metadata_fetcher).and_return(git_metadata_fetcher)
        allow(git_metadata_fetcher).to receive(:refs_for_tag_with_detail).and_return(git_tag_with_detail)
      end

      it "returns an array of GitTagWithDetail objects" do
        result = checker.refs_for_tag_with_detail

        expect(result).to be_an(Array)
        expect(result.size).to eq(2)
        expect(result.first).to be_a(Dependabot::GitTagWithDetail)
        expect(result.first.tag).to eq("v1.0.0")
        expect(result.first.release_date).to eq("2023-01-01")
        expect(result.last.tag).to eq("v1.1.0")
        expect(result.last.release_date).to eq("2023-02-01")
      end
    end

    context "when the metadata fetcher returns an empty array" do
      before do
        allow(checker).to receive(:local_repo_git_metadata_fetcher).and_return(git_metadata_fetcher)
        allow(git_metadata_fetcher).to receive(:refs_for_tag_with_detail).and_return([])
      end

      it "returns an empty array" do
        result = checker.refs_for_tag_with_detail

        expect(result).to eq([])
      end
    end

    context "when the metadata fetcher raises an error" do
      before do
        allow(checker).to receive(:local_repo_git_metadata_fetcher).and_return(git_metadata_fetcher)
        allow(git_metadata_fetcher).to receive(:refs_for_tag_with_detail)
                                   .and_raise(Dependabot::GitDependenciesNotReachable, "Error fetching metadata")
      end

      it "raises a GitDependenciesNotReachable error" do
        expect { checker.refs_for_tag_with_detail }.to raise_error(Dependabot::GitDependenciesNotReachable)
      end
    end
  end

  describe "#tag_is_prerelease?" do
    subject { checker.send(:tag_is_prerelease?, tag) }

    let(:tag) { Dependabot::GitRef.new(name: "v1.2.3", commit_sha: "abc123") }

    context "when tag has prerelease suffix" do
      let(:tag) { Dependabot::GitRef.new(name: "v1.2.3-beta", commit_sha: "abc123") }

      it { is_expected.to be(true) }
    end

    context "when tag has no prerelease suffix but is marked as prerelease on GitHub" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "master"
        }
      end

      before do
        stub_request(:get, "https://api.github.com/repos/gocardless/business/releases?per_page=100")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: [
              {
                tag_name: "v1.2.3",
                prerelease: true,
                draft: false
              }
            ].to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it { is_expected.to be(true) }
    end

    context "when tag has no prerelease suffix and is not marked as prerelease on GitHub" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "master"
        }
      end

      before do
        stub_request(:get, "https://api.github.com/repos/gocardless/business/releases?per_page=100")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: [
              {
                tag_name: "v1.2.3",
                prerelease: false,
                draft: false
              }
            ].to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it { is_expected.to be(false) }
    end

    context "when tag is not found on GitHub" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "master"
        }
      end

      before do
        stub_request(:get, "https://api.github.com/repos/gocardless/business/releases?per_page=100")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: [].to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it { is_expected.to be(false) }
    end

    context "when dependency is not from GitHub" do
      let(:source) do
        {
          type: "git",
          url: "https://gitlab.com/some/repo",
          branch: "master",
          ref: "master"
        }
      end

      it { is_expected.to be(false) }
    end
  end

  describe "#github_release_prerelease?" do
    subject { checker.send(:github_release_prerelease?, tag_name) }

    let(:tag_name) { "v1.2.3" }

    context "when dependency is from GitHub and release is marked as prerelease" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "master"
        }
      end

      before do
        stub_request(:get, "https://api.github.com/repos/gocardless/business/releases?per_page=100")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: [
              {
                tag_name: "v1.2.3",
                prerelease: true,
                draft: false
              }
            ].to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it { is_expected.to be(true) }
    end

    context "when dependency is from GitHub and release is not marked as prerelease" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "master"
        }
      end

      before do
        stub_request(:get, "https://api.github.com/repos/gocardless/business/releases?per_page=100")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: [
              {
                tag_name: "v1.2.3",
                prerelease: false,
                draft: false
              }
            ].to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it { is_expected.to be(false) }
    end

    context "when dependency is from GitHub but release is not found" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "master"
        }
      end

      before do
        stub_request(:get, "https://api.github.com/repos/gocardless/business/releases?per_page=100")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: [
              {
                tag_name: "v1.0.0",
                prerelease: false,
                draft: false
              }
            ].to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it { is_expected.to be(false) }
    end

    context "when dependency is from GitHub and release is a draft" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "master"
        }
      end

      before do
        stub_request(:get, "https://api.github.com/repos/gocardless/business/releases?per_page=100")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: [
              {
                tag_name: "v1.2.3",
                prerelease: false,
                draft: true
              }
            ].to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it { is_expected.to be(false) }
    end

    context "when dependency is not from GitHub" do
      let(:source) do
        {
          type: "git",
          url: "https://gitlab.com/some/repo",
          branch: "master",
          ref: "master"
        }
      end

      it { is_expected.to be(false) }
    end

    context "when GitHub API returns an error" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "master"
        }
      end

      before do
        stub_request(:get, "https://api.github.com/repos/gocardless/business/releases?per_page=100")
          .with(headers: { "Authorization" => "token token" })
          .to_return(status: 500, body: "Internal Server Error")
      end

      it { is_expected.to be(false) }
    end

    context "when GitHub API rate limit is exceeded" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "master"
        }
      end

      before do
        stub_request(:get, "https://api.github.com/repos/gocardless/business/releases?per_page=100")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 403,
            body: { message: "API rate limit exceeded" }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it { is_expected.to be(false) }
    end
  end

  describe "#github_releases" do
    subject { checker.send(:github_releases) }

    context "when dependency is from GitHub" do
      let(:source) do
        {
          type: "git",
          url: "https://github.com/gocardless/business",
          branch: "master",
          ref: "master"
        }
      end

      context "when API call succeeds" do
        before do
          stub_request(:get, "https://api.github.com/repos/gocardless/business/releases?per_page=100")
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: [
                { tag_name: "v1.0.0", prerelease: false, draft: false },
                { tag_name: "v2.0.0-beta", prerelease: true, draft: false }
              ].to_json,
              headers: { "Content-Type" => "application/json" }
            )
        end

        it "returns the releases" do
          releases = checker.send(:github_releases)
          expect(releases.length).to eq(2)
          expect(releases.first).to have_attributes(tag_name: "v1.0.0", prerelease: false)
          expect(releases.last).to have_attributes(tag_name: "v2.0.0-beta", prerelease: true)
        end

        it "caches the result" do
          # First call
          checker.send(:github_releases)
          # Second call should not trigger another API request
          checker.send(:github_releases)

          expect(WebMock).to have_requested(:get, "https://api.github.com/repos/gocardless/business/releases?per_page=100")
            .with(headers: { "Authorization" => "token token" })
            .once
        end
      end

      context "when API call fails" do
        before do
          stub_request(:get, "https://api.github.com/repos/gocardless/business/releases?per_page=100")
            .with(headers: { "Authorization" => "token token" })
            .to_return(status: 404, body: { message: "Not Found" }.to_json)
        end

        it "returns an empty array" do
          expect(checker.send(:github_releases)).to eq([])
        end
      end

      context "when Octokit raises an error" do
        before do
          mock_client = double("GithubWithRetries")
          allow(Dependabot::Clients::GithubWithRetries)
            .to receive(:for_source)
            .and_return(mock_client)
          allow(mock_client)
            .to receive(:releases)
            .and_raise(Octokit::Forbidden.new)
        end

        it "returns an empty array" do
          expect(checker.send(:github_releases)).to eq([])
        end
      end
    end

    context "when dependency is not from GitHub" do
      let(:source) do
        {
          type: "git",
          url: "https://gitlab.com/some/repo",
          branch: "master",
          ref: "master"
        }
      end

      before do
        allow(checker).to receive(:listing_source_url).and_return("https://gitlab.com/some/repo")
      end

      it "returns an empty array" do
        expect(checker.send(:github_releases)).to eq([])
      end
    end

    context "when dependency has no source" do
      let(:source) { nil }

      before do
        allow(checker).to receive(:listing_source_url).and_return(nil)
      end

      it "returns an empty array" do
        expect(checker.send(:github_releases)).to eq([])
      end
    end
  end
end
