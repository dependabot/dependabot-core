# typed: strict
# frozen_string_literal: true

require "json"
require "time"
require "excon"
require "nokogiri"
require "spec_helper"
require "sorbet-runtime"
require "dependabot/registry_client"
require "dependabot/git_submodules"
require "dependabot/package/package_release"
require "dependabot/package/package_details"
require "dependabot/dependency"
require "dependabot/git_submodules/package/package_details_fetcher"

RSpec.describe Dependabot::GitSubmodules::Package::PackageDetailsFetcher do
  extend T::Sig

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(T::Array[Dependabot::Credential]) }
  subject(:credentials) do
    [Dependabot::Credential.new(
      "type" => "git_source",
      "host" => "github.com",
      "username" => "x-access-token",
      "password" => "token"
    )]
  end

  sig { returns(String) }
  let(:branch) { "master" }

  sig { returns(Dependabot::GitSubmodules::Package::PackageDetailsFetcher) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  let(:details_fetcher_instance) do
    described_class.new(
      dependency: dependency,
      credentials: credentials
    )
  end
  sig { returns(String) }
  let(:url) { "https://github.com/example/manifesto.git" }

  sig { returns(Dependabot::Dependency) }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: "manifesto",
      version: "2468a02a6230e59ed1232d95d1ad3ef157195b03",
      requirements: [{
        file: ".gitmodules",
        requirement: nil,
        groups: [],
        source: { type: "git", url: url, branch: branch, ref: branch }
      }],
      package_manager: "submodules"
    )
  end
  sig { returns(Dependabot::GitSubmodules::Package::PackageDetailsFetcher) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  let(:checker) do
    described_class.new(
      dependency: dependency,
      credentials: [Dependabot::Credential.new(
        {
          "type" => "git_source",
          "host" => "github.com",
          "username" => "x-access-token",
          "password" => "token"
        }
      )]
    )
  end

  # rubocop:enable RSpec/ScatteredLet

  describe "#latest_version" do
    context "when the response is git based" do
      sig { returns(T.nilable(T::Array[Dependabot::Package::PackageRelease])) }
      subject { checker.available_versions }

      sig { returns(String) }
      let(:git_url) { "https://github.com/example/manifesto.git" }

      before do
        stub_request(:get, git_url + "/info/refs?service=git-upload-pack")
          .to_return(
            status: 200,
            body: fixture("upload_packs", "manifesto"),
            headers: {
              "content-type" => "application/x-git-upload-pack-advertisement"
            }
          )
      end

      it "returns the latest version tag" do
        expect(T.must(T.must(checker.available_versions).last).tag)
          .to eq("fe1b155799ab728fae7d3edd5451c35942d711c4")
      end
    end

    context "when the repo can't be found" do
      sig { returns(String) }
      let(:git_url) { "https://github.com/example/manifesto.git" }

      before do
        stub_request(:get, git_url + "/info/refs?service=git-upload-pack")
          .to_return(status: 404)
      end

      it "raises a GitDependenciesNotReachable error" do
        expect { checker.available_versions }.to raise_error do |error|
          expect(error).to be_a(Dependabot::GitDependenciesNotReachable)
          expect(error.dependency_urls)
            .to eq(["https://github.com/example/manifesto.git"])
        end
      end
    end

    describe "#available_versions" do
      it "returns an array of package releases" do
        parsed_results = T.let([], T::Array[Dependabot::GitTagWithDetail])
        parsed_results << Dependabot::GitTagWithDetail.new(
          tag: "95a470a557091cdbdc9f68a178b60bdabncd",
          release_date: "2024-01-01T00:00:00Z"
        )

        allow(checker).to receive_messages(
          build_sha_to_tags: {},
          fetch_tags_and_release_date: parsed_results
        )

        releases = T.must(checker.available_versions)

        expect(releases.size).to eq(1)
        expect(releases.fetch(0).tag).to eq("95a470a557091cdbdc9f68a178b60bdabncd")
        expect(releases.fetch(0).released_at).to eq(Time.parse("2024-01-01 00:00:00 UTC"))
      end

      it "fetches latest tag info if no versions metadata is available" do
        allow(checker).to receive_messages(
          build_sha_to_tags: {},
          fetch_tags_and_release_date: []
        )
        allow_any_instance_of(Dependabot::GitCommitChecker).to receive(:head_commit_for_current_branch) # rubocop:disable RSpec/AnyInstance
          .and_return("95a470a557091cdbdc9f68a178b60bd142c")

        releases = T.must(checker.available_versions)
        expect(releases.size).to eq(1)
        expect(releases.fetch(0).tag).to eq("95a470a557091cdbdc9f68a178b60bd142c")
      end

      it "gives priority to tags if available" do
        parsed_results = T.let([], T::Array[Dependabot::GitTagWithDetail])
        parsed_results << Dependabot::GitTagWithDetail.new(
          tag: "95a470a557091cdbdc9f68a178b60bdabncd",
          release_date: "2024-01-01T00:00:00Z"
        )

        allow(checker).to receive_messages(
          build_sha_to_tags: { "95a470a557091cdbdc9f68a178b60bdabncd" => ["v1.0.0"] },
          fetch_tags_and_release_date: parsed_results
        )

        releases = T.must(checker.available_versions)
        expect(releases.size).to eq(2)
        expect(releases.fetch(0).version.semver_parts).to eq([1, 0, 0])
        expect(releases.fetch(0).tag).to eq("95a470a557091cdbdc9f68a178b60bdabncd")
        expect(releases.fetch(1).version.semver_parts).to eq([0, 0, 0])
        expect(releases.fetch(1).tag).to eq("95a470a557091cdbdc9f68a178b60bdabncd")
      end

      it "prioritizes a four-part release tag over newer untagged commits" do
        tagged_sha = "e844e5b26f46bb77479f063029595293aa8f812d"
        untagged_sha = "33a9ede8d9914299d9262539c576a15bd0a19621"
        parsed_results = [
          Dependabot::GitTagWithDetail.new(tag: untagged_sha),
          Dependabot::GitTagWithDetail.new(tag: tagged_sha)
        ]

        allow(checker).to receive_messages(
          build_sha_to_tags: { tagged_sha => ["n13.0.19.0"] },
          fetch_tags_and_release_date: parsed_results
        )

        releases = T.must(checker.available_versions)

        expect(releases.find { |release| release.tag == tagged_sha }&.version&.to_s).to eq("13.0.19.0")
        expect(releases.max_by(&:version)&.tag).to eq(tagged_sha)
      end

      it "ignores tags that aren't valid semver" do
        parsed_results = T.let([], T::Array[Dependabot::GitTagWithDetail])
        parsed_results << Dependabot::GitTagWithDetail.new(
          tag: "95a470a557091cdbdc9f68a178b60bdabncd",
          release_date: "2024-01-01T00:00:00Z"
        )

        allow(checker).to receive_messages(
          build_sha_to_tags: { "95a470a557091cdbdc9f68a178b60bdabncd" => ["not-a-version"] },
          fetch_tags_and_release_date: parsed_results
        )

        releases = T.must(checker.available_versions)
        expect(releases.size).to eq(1)
        expect(releases.fetch(0).version.semver_parts).to eq([0, 0, 0])
        expect(releases.fetch(0).tag).to eq("95a470a557091cdbdc9f68a178b60bdabncd")
      end

      it "ignores tags that are referring to unknown commits" do
        parsed_results = T.let([], T::Array[Dependabot::GitTagWithDetail])
        parsed_results << Dependabot::GitTagWithDetail.new(
          tag: "95a470a557091cdbdc9f68a178b60bdabncd",
          release_date: "2024-01-01T00:00:00Z"
        )

        allow(checker).to receive_messages(
          build_sha_to_tags: {
            "2468a02a6230e59ed1232d95d1ad3ef157195b03" => ["v2.0.0"],
            "95a470a557091cdbdc9f68a178b60bdabncd" => ["v1.0.0"]
          },
          fetch_tags_and_release_date: parsed_results
        )

        releases = T.must(checker.available_versions)
        expect(releases.size).to eq(2)
        expect(releases.fetch(0).version.semver_parts).to eq([1, 0, 0])
        expect(releases.fetch(0).tag).to eq("95a470a557091cdbdc9f68a178b60bdabncd")
        expect(releases.fetch(1).version.semver_parts).to eq([0, 0, 0])
        expect(releases.fetch(1).tag).to eq("95a470a557091cdbdc9f68a178b60bdabncd")
      end

      it "returns all tags if multiple tags point to the same commit" do
        parsed_results = T.let([], T::Array[Dependabot::GitTagWithDetail])
        parsed_results << Dependabot::GitTagWithDetail.new(
          tag: "95a470a557091cdbdc9f68a178b60bdabncd",
          release_date: "2024-01-01T00:00:00Z"
        )

        allow(checker).to receive_messages(
          build_sha_to_tags: {
            "95a470a557091cdbdc9f68a178b60bdabncd" => ["v2.0.0", "v1.0.0"]
          },
          fetch_tags_and_release_date: parsed_results
        )

        releases = T.must(checker.available_versions)
        expect(releases.size).to eq(3)
        expect(releases.fetch(0).version.semver_parts).to eq([2, 0, 0])
        expect(releases.fetch(0).tag).to eq("95a470a557091cdbdc9f68a178b60bdabncd")
        expect(releases.fetch(1).version.semver_parts).to eq([1, 0, 0])
        expect(releases.fetch(1).tag).to eq("95a470a557091cdbdc9f68a178b60bdabncd")
        expect(releases.fetch(2).version.semver_parts).to eq([0, 0, 0])
        expect(releases.fetch(2).tag).to eq("95a470a557091cdbdc9f68a178b60bdabncd")
      end
    end
  end

  context "with GitHub commit pages" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(String) }
    let(:commits_url) { "https://api.github.com/repos/example/manifesto/commits" }

    sig { returns(T::Array[Object]) }
    let(:commit_entries) do
      [
        commit_entry("newer-commit", date: "2024-01-01T00:00:00Z"),
        { "sha" => ["sentinel-sha-value"], "commit" => { "committer" => { "date" => nil } } }
      ]
    end

    sig { returns(String) }
    let(:commits_body) { JSON.generate(commit_entries) }
    # rubocop:enable RSpec/ScatteredLet

    sig { params(sha: String, date: T.nilable(String)).returns(T::Hash[String, Object]) }
    def commit_entry(sha, date: nil)
      { "sha" => sha, "commit" => { "committer" => { "date" => date } } }
    end

    before do
      stub_request(:get, url + "/info/refs?service=git-upload-pack")
        .to_return(
          status: 200,
          body: fixture("upload_packs", "manifesto"),
          headers: { "content-type" => "application/x-git-upload-pack-advertisement" }
        )
      stub_request(:get, commits_url)
        .with(query: { "per_page" => "100", "sha" => branch })
        .to_return(status: 200, body: commits_body)
      allow(Dependabot.logger).to receive(:error)
    end

    it "logs the consumed commit field and retains the valid prefix" do
      releases = T.must(checker.available_versions)

      expect(releases.map(&:tag)).to eq(["newer-commit"])
      expect(Dependabot.logger).to have_received(:error).with(/Git submodule commits\[1\].sha must be a string\z/)
      expect(Dependabot.logger).not_to have_received(:error).with(/sentinel-sha-value/)

      stub_request(:get, commits_url)
        .with(query: { "per_page" => "100", "sha" => branch })
        .to_return(body: JSON.generate([commit_entry("newer-commit"), commit_entry(T.must(dependency.version))]))

      expect(T.must(checker.available_versions).map(&:tag))
        .to eq(%w(newer-commit 2468a02a6230e59ed1232d95d1ad3ef157195b03))
      WebMock.assert_requested(:get, commits_url, query: { "per_page" => "100", "sha" => branch }, times: 2)
    end

    context "when the current commit precedes malformed rows" do
      sig { returns(T::Array[Object]) }
      let(:commit_entries) do
        [
          commit_entry("newer-commit", date: "2024-01-01T00:00:00Z"),
          { "sha" => "2468a02a6230e59ed1232d95d1ad3ef157195b03", "commit" => { "committer" => {} } },
          false
        ]
      end

      it "includes the current commit without inspecting the remaining page" do
        releases = T.must(checker.available_versions)

        expect(releases.map(&:tag)).to eq(%w(newer-commit 2468a02a6230e59ed1232d95d1ad3ef157195b03))
        expect(releases.map { |release| release.version.to_s }).to eq(["0.0.0.pre.0.2", "0.0.0.pre.0.1"])
        expect(releases.map(&:released_at)).to eq([Time.utc(2024, 1, 1), nil])
        expect(Dependabot.logger).not_to have_received(:error)
      end
    end

    context "with a continuation page" do
      sig { returns(T::Array[Object]) }
      let(:commit_entries) { Array.new(100) { |index| commit_entry("first-#{index}") } }

      before do
        stub_request(:get, commits_url)
          .with(query: { "per_page" => "100", "sha" => "first-99" })
          .to_return(body: JSON.generate([false, commit_entry(T.must(dependency.version))]))
      end

      it "uses the cursor and drops the first raw row before decoding" do
        releases = T.must(checker.available_versions)

        expect(releases.length).to eq(101)
        expect(releases.map(&:tag).values_at(0, 99, 100))
          .to eq(%w(first-0 first-99 2468a02a6230e59ed1232d95d1ad3ef157195b03))
        expect(Dependabot.logger).not_to have_received(:error)
        WebMock.assert_requested(:get, commits_url, query: { "per_page" => "100", "sha" => "first-99" }, times: 1)
      end
    end

    context "when the target is crossed within a page" do
      sig { returns(T::Array[Object]) }
      let(:commit_entries) { Array.new(100) { |index| commit_entry("revision-#{index}") } }

      before do
        (1..5).each do |page|
          cursor = 99 * page
          entries = Array.new(100) { |index| commit_entry("revision-#{cursor + index}") }
          stub_request(:get, commits_url)
            .with(query: { "per_page" => "100", "sha" => "revision-#{cursor}" })
            .to_return(body: JSON.generate(entries))
        end
      end

      it "keeps the existing page-granular threshold and synthetic numbering" do
        releases = T.must(checker.available_versions)

        expect(releases.length).to eq(595)
        expect(releases.map(&:tag).values_at(0, 594)).to eq(%w(revision-0 revision-594))
        expect(releases.map { |release| release.version.to_s }.values_at(0, 594))
          .to eq(["0.0.0.pre.0.595", "0.0.0.pre.0.1"])
        expect(Dependabot.logger).not_to have_received(:error)
      end
    end

    context "with an empty page" do
      sig { returns(T::Array[Object]) }
      let(:commit_entries) { [] }

      it "falls back to the current branch head" do
        expect(T.must(checker.available_versions).map(&:tag)).to eq(["fe1b155799ab728fae7d3edd5451c35942d711c4"])
        expect(Dependabot.logger).not_to have_received(:error)
      end
    end

    context "with a malformed first record" do
      sig { returns(T::Array[Object]) }
      let(:commit_entries) { [false] }

      it "logs the field error and uses the head fallback" do
        expect(T.must(checker.available_versions).map(&:tag)).to eq(["fe1b155799ab728fae7d3edd5451c35942d711c4"])
        expect(Dependabot.logger).to have_received(:error).with(/Git submodule commits\[0\] must be an object\z/)
      end
    end

    context "with a non-array response" do
      sig { returns(String) }
      let(:commits_body) { "{}" }

      it "logs the response error and uses the head fallback" do
        expect(T.must(checker.available_versions).map(&:tag)).to eq(["fe1b155799ab728fae7d3edd5451c35942d711c4"])
        expect(Dependabot.logger).to have_received(:error).with(/Git submodule commit response must be an array\z/)
      end
    end

    context "with a non-200 page" do
      before do
        stub_request(:get, commits_url)
          .with(query: { "per_page" => "100", "sha" => branch })
          .to_return(status: 404, body: "{")
      end

      it "leaves the body undecoded and preserves the head fallback" do
        expect(T.must(checker.available_versions).map(&:tag)).to eq(["fe1b155799ab728fae7d3edd5451c35942d711c4"])
        expect(Dependabot.logger).to have_received(:error).once
      end
    end

    context "with an invalid date string" do
      sig { returns(T::Array[Object]) }
      let(:commit_entries) { [commit_entry("newer-commit", date: "not-a-date")] }

      it "preserves date interpretation outside the prefix rescue" do
        expect { checker.available_versions }.to raise_error(ArgumentError)
        expect(Dependabot.logger).not_to have_received(:error)
      end
    end
  end
end
