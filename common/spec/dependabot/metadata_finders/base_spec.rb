# typed: true
# frozen_string_literal: true

require "octokit"
require "spec_helper"
require "dependabot/source"
require "dependabot/dependency"
require "dependabot/metadata_finders/base"

RSpec.describe Dependabot::MetadataFinders::Base do
  subject(:finder) do
    described_class.new(dependency: dependency, credentials: credentials)
  end

  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: dependency_version,
      requirements:
        [{ file: "Gemfile", requirement: ">= 0", groups: [], source: nil }],
      previous_requirements:
        [{ file: "Gemfile", requirement: ">= 0", groups: [], source: nil }],
      previous_version: dependency_previous_version,
      package_manager: "bundler"
    )
  end
  let(:source) do
    Dependabot::Source.new(
      provider: "github",
      repo: "gocardless/#{dependency_name}"
    )
  end
  let(:dependency_name) { "business" }
  let(:dependency_version) { "1.4.0" }
  let(:dependency_previous_version) { "1.0.0" }
  let(:credentials) do
    [{
      "type" => "git_source",
      "host" => "github.com",
      "username" => "x-access-token",
      "password" => "token"
    }]
  end

  before do
    allow(finder).to receive(:source).and_return(source)
    stub_request(:get, "https://api.github.com/repos/gocardless/business")
      .to_return(status: 200, body: { private: false }.to_json, headers: { "Content-Type" => "application/json" })
  end

  describe "#source_url" do
    subject(:source_url) { finder.source_url }

    it { is_expected.to eq("https://github.com/gocardless/business") }

    context "with a bitbucket source" do
      let(:source) do
        Dependabot::Source.new(
          provider: "bitbucket",
          repo: "org/#{dependency_name}"
        )
      end

      it { is_expected.to eq("https://bitbucket.org/org/business") }
    end

    context "without a source" do
      let(:source) { nil }

      it { is_expected.to be_nil }
    end

    context "when there is a directory" do
      before { source.directory = "my/directory" }

      it "doesn't include the directory (since it is unreliable)" do
        expect(source_url)
          .to eq("https://github.com/gocardless/business")
      end

      context "when there is a package manager with reliable source directories" do
        before do
          allow(finder)
            .to receive(:reliable_source_directory?)
            .and_return(true)
        end

        it "includes the directory" do
          expect(source_url)
            .to eq(
              "https://github.com/gocardless/business/tree/HEAD/my/directory"
            )
        end

        context "when the directory starts with ./" do
          before { source.directory = "./my/directory" }

          it "joins the directory correctly" do
            expect(source_url)
              .to eq(
                "https://github.com/gocardless/business/tree/HEAD/my/directory"
              )
          end
        end
      end
    end
  end

  describe "#commits_url" do
    subject { finder.commits_url }

    let(:dummy_commits_finder) do
      instance_double(Dependabot::MetadataFinders::Base::CommitsFinder)
    end

    it "delegates to CommitsFinder (and caches the instance)" do
      expect(Dependabot::MetadataFinders::Base::CommitsFinder)
        .to receive(:new)
        .with(
          credentials: credentials,
          source: source,
          dependency: dependency
        ).once.and_return(dummy_commits_finder)
      expect(dummy_commits_finder)
        .to receive(:commits_url).twice
        .and_return("https://example.com/commits")
      expect(finder.commits_url).to eq("https://example.com/commits")
      expect(finder.commits_url).to eq("https://example.com/commits")
    end
  end

  describe "#commits" do
    subject { finder.commits }

    let(:dummy_commits_finder) do
      instance_double(Dependabot::MetadataFinders::Base::CommitsFinder)
    end

    it "delegates to CommitsFinder (and caches the instance)" do
      expect(Dependabot::MetadataFinders::Base::CommitsFinder)
        .to receive(:new)
        .with(
          credentials: credentials,
          source: source,
          dependency: dependency
        ).once.and_return(dummy_commits_finder)
      expect(dummy_commits_finder)
        .to receive(:commits).twice
        .and_return(%w(some commits))
      expect(finder.commits).to eq(%w(some commits))
      expect(finder.commits).to eq(%w(some commits))
    end
  end

  describe "#changelog_url" do
    subject { finder.changelog_url }

    let(:dummy_changelog_finder) do
      instance_double(Dependabot::MetadataFinders::Base::ChangelogFinder)
    end

    it "delegates to ChangelogFinder (and caches the instance)" do
      expect(Dependabot::MetadataFinders::Base::ChangelogFinder)
        .to receive(:new)
        .with(
          credentials: credentials,
          source: source,
          dependency: dependency,
          suggested_changelog_url: nil
        ).once.and_return(dummy_changelog_finder)
      expect(dummy_changelog_finder)
        .to receive(:changelog_url).twice
        .and_return("https://example.com/CHANGELOG.md")
      expect(finder.changelog_url).to eq("https://example.com/CHANGELOG.md")
      expect(finder.changelog_url).to eq("https://example.com/CHANGELOG.md")
    end
  end

  describe "#changelog_text" do
    subject { finder.changelog_text }

    let(:dummy_changelog_finder) do
      instance_double(Dependabot::MetadataFinders::Base::ChangelogFinder)
    end

    it "delegates to ChangelogFinder (and caches the instance)" do
      expect(Dependabot::MetadataFinders::Base::ChangelogFinder)
        .to receive(:new)
        .with(
          credentials: credentials,
          source: source,
          dependency: dependency,
          suggested_changelog_url: nil
        ).once.and_return(dummy_changelog_finder)
      expect(dummy_changelog_finder)
        .to receive(:changelog_text).twice
        .and_return("Such changelog")
      expect(finder.changelog_text).to eq("Such changelog")
      expect(finder.changelog_text).to eq("Such changelog")
    end
  end

  describe "#upgrade_guide_url" do
    subject { finder.upgrade_guide_url }

    let(:dummy_changelog_finder) do
      instance_double(Dependabot::MetadataFinders::Base::ChangelogFinder)
    end

    it "delegates to ChangelogFinder (and caches the instance)" do
      expect(Dependabot::MetadataFinders::Base::ChangelogFinder)
        .to receive(:new)
        .with(
          credentials: credentials,
          source: source,
          dependency: dependency,
          suggested_changelog_url: nil
        ).once.and_return(dummy_changelog_finder)
      expect(dummy_changelog_finder)
        .to receive(:upgrade_guide_url).twice
        .and_return("https://example.com/CHANGELOG.md")
      expect(finder.upgrade_guide_url).to eq("https://example.com/CHANGELOG.md")
      expect(finder.upgrade_guide_url).to eq("https://example.com/CHANGELOG.md")
    end
  end

  describe "#upgrade_guide_text" do
    subject { finder.upgrade_guide_text }

    let(:dummy_changelog_finder) do
      instance_double(Dependabot::MetadataFinders::Base::ChangelogFinder)
    end

    it "delegates to ReleaseFinder (and caches the instance)" do
      expect(Dependabot::MetadataFinders::Base::ChangelogFinder)
        .to receive(:new)
        .with(
          credentials: credentials,
          source: source,
          dependency: dependency,
          suggested_changelog_url: nil
        ).once.and_return(dummy_changelog_finder)
      expect(dummy_changelog_finder)
        .to receive(:upgrade_guide_text).twice
        .and_return("Some upgrade guide notes")
      expect(finder.upgrade_guide_text).to eq("Some upgrade guide notes")
      expect(finder.upgrade_guide_text).to eq("Some upgrade guide notes")
    end
  end

  describe "#releases_url" do
    subject { finder.releases_url }

    let(:dummy_release_finder) do
      instance_double(Dependabot::MetadataFinders::Base::ReleaseFinder)
    end

    it "delegates to ReleaseFinder (and caches the instance)" do
      expect(Dependabot::MetadataFinders::Base::ReleaseFinder)
        .to receive(:new)
        .with(
          credentials: credentials,
          source: source,
          dependency: dependency
        ).once.and_return(dummy_release_finder)
      expect(dummy_release_finder)
        .to receive(:releases_url).twice
        .and_return("https://example.com/RELEASES.md")
      expect(finder.releases_url).to eq("https://example.com/RELEASES.md")
      expect(finder.releases_url).to eq("https://example.com/RELEASES.md")
    end
  end

  describe "#releases_text" do
    subject { finder.releases_text }

    let(:dummy_release_finder) do
      instance_double(Dependabot::MetadataFinders::Base::ReleaseFinder)
    end

    it "delegates to ReleaseFinder (and caches the instance)" do
      expect(Dependabot::MetadataFinders::Base::ReleaseFinder)
        .to receive(:new)
        .with(
          credentials: credentials,
          source: source,
          dependency: dependency
        ).once.and_return(dummy_release_finder)
      expect(dummy_release_finder)
        .to receive(:releases_text).twice
        .and_return("Some release notes")
      expect(finder.releases_text).to eq("Some release notes")
      expect(finder.releases_text).to eq("Some release notes")
    end
  end

  describe "reading content from a source named by package metadata" do
    let(:json_headers) { { "Content-Type" => "application/json" } }

    def changelog_finder_args
      args = T.let(nil, T.nilable(T::Hash[Symbol, Object]))
      allow(Dependabot::MetadataFinders::Base::ChangelogFinder).to receive(:new) do |**kwargs|
        args = kwargs
        instance_double(Dependabot::MetadataFinders::Base::ChangelogFinder, changelog_url: nil)
      end
      finder.changelog_url
      args
    end

    context "when the repository is private" do
      before do
        stub_request(:get, "https://api.github.com/repos/gocardless/business")
          .to_return(status: 200, body: { private: true }.to_json, headers: json_headers)
      end

      it "doesn't read changelogs, releases or commits from it" do
        allow(Dependabot::MetadataFinders::Base::ReleaseFinder)
          .to receive(:new)
          .and_return(instance_double(Dependabot::MetadataFinders::Base::ReleaseFinder, releases_url: nil))
        allow(Dependabot::MetadataFinders::Base::CommitsFinder)
          .to receive(:new)
          .and_return(instance_double(Dependabot::MetadataFinders::Base::CommitsFinder, commits_url: nil))

        expect(changelog_finder_args).to include(source: nil)
        finder.releases_url
        finder.commits_url
        expect(Dependabot::MetadataFinders::Base::ReleaseFinder)
          .to have_received(:new).with(hash_including(source: nil))
        expect(Dependabot::MetadataFinders::Base::CommitsFinder)
          .to have_received(:new).with(hash_including(source: nil))
      end

      it "still links to it" do
        expect(finder.source_url).to eq("https://github.com/gocardless/business")
      end

      context "when the finder's source comes from the repository being updated" do
        before { allow(finder).to receive(:source_from_package_metadata?).and_return(false) }

        it "reads content without checking visibility" do
          expect(changelog_finder_args).to include(source: source)
          expect(a_request(:get, "https://api.github.com/repos/gocardless/business")).not_to have_been_made
        end
      end
    end

    context "when the repository's visibility can't be determined" do
      before do
        stub_request(:get, "https://api.github.com/repos/gocardless/business").to_return(status: 404)
      end

      it "doesn't read content from it" do
        expect(changelog_finder_args).to include(source: nil)
      end
    end

    context "when the repository isn't on github.com" do
      let(:source) { Dependabot::Source.new(provider: "gitlab", repo: "gocardless/business") }

      it "doesn't read content from it" do
        expect(changelog_finder_args).to include(source: nil)
      end
    end

    context "when the directory leaves the repository" do
      before { source.directory = "../../../other-org/other-repo/contents" }

      it "doesn't read content from it" do
        expect(changelog_finder_args).to include(source: nil)
        expect(a_request(:get, "https://api.github.com/repos/gocardless/business")).not_to have_been_made
      end
    end

    context "when the directory is percent-encoded" do
      before { source.directory = "%2e%2e/%2e%2e/other-org/other-repo" }

      it "doesn't read content from it" do
        expect(changelog_finder_args).to include(source: nil)
      end
    end

    context "when the directory uses backslashes" do
      before { source.directory = "..\\..\\other-org\\other-repo" }

      it "doesn't read content from it" do
        expect(changelog_finder_args).to include(source: nil)
      end
    end

    context "when the directory is inside the repository" do
      before { source.directory = "packages/business" }

      it "reads content from it" do
        expect(changelog_finder_args).to include(source: source)
      end
    end

    context "with a suggested changelog URL whose fragment names another repository" do
      before do
        allow(finder).to receive(:suggested_changelog_url).and_return(
          "https://ghe.example.com/other-org/other-repo/blob/main/CHANGELOG.md#https://github.com/gocardless/business"
        )
      end

      it "doesn't read the suggested changelog" do
        expect(changelog_finder_args).to include(source: source, suggested_changelog_url: nil)
        expect(a_request(:get, /ghe\.example\.com/)).not_to have_been_made
      end
    end

    context "with a suggested changelog URL" do
      before do
        allow(finder).to receive(:suggested_changelog_url).and_return(
          "https://github.com/other-org/other-repo/blob/main/CHANGELOG.md"
        )
      end

      context "when the suggested repository is private" do
        before do
          stub_request(:get, "https://api.github.com/repos/other-org/other-repo")
            .to_return(status: 200, body: { private: true }.to_json, headers: json_headers)
        end

        it "doesn't read the suggested changelog" do
          expect(changelog_finder_args).to include(source: source, suggested_changelog_url: nil)
        end
      end

      context "when the suggested repository is public" do
        before do
          stub_request(:get, "https://api.github.com/repos/other-org/other-repo")
            .to_return(status: 200, body: { private: false }.to_json, headers: json_headers)
        end

        it "reads the suggested changelog" do
          expect(changelog_finder_args).to include(
            suggested_changelog_url: "https://github.com/other-org/other-repo/blob/main/CHANGELOG.md"
          )
        end
      end
    end

    context "with a suggested changelog URL without a scheme" do
      let(:suggested_url) { "github.com/other-org/other-repo/blob/main/CHANGELOG.md" }

      before do
        allow(finder).to receive(:suggested_changelog_url).and_return(suggested_url)
        stub_request(:get, "https://api.github.com/repos/other-org/other-repo")
          .to_return(status: 200, body: { private: false }.to_json, headers: json_headers)
      end

      it "reads the suggested changelog when the repository is public" do
        expect(changelog_finder_args).to include(suggested_changelog_url: suggested_url)
      end

      context "when it is protocol-relative" do
        let(:suggested_url) { "//github.com/other-org/other-repo/blob/main/CHANGELOG.md" }

        it "reads the suggested changelog when the repository is public" do
          expect(changelog_finder_args).to include(suggested_changelog_url: suggested_url)
        end
      end
    end
  end
end
