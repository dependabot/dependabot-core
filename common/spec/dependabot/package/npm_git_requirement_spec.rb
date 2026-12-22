# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/package/npm_git_requirement"

RSpec.describe Dependabot::Package::NpmGitRequirement do
  describe ".parse" do
    it "keeps a numeric Git ref distinct from a semver constraint" do
      git = T.must(described_class.parse("owner/repo#1.2.3"))

      expect(git.semver).to be_nil
      expect(git.source).to eq(type: "git", url: "https://github.com/owner/repo", branch: nil, ref: "1.2.3")
    end

    it "preserves the host, port and repository spelling for SSH dependencies" do
      git = T.must(described_class.parse("git+ssh://git@code.example:1234/Org/Repo.git#tag"))

      expect(git.url).to eq("https://code.example:1234/Org/Repo.git")
      expect(git.ref).to eq("tag")
    end

    it "recognizes explicit and shorthand semver fragments" do
      expect(described_class.parse("gitlab:org/repo#semver:~1.2"))
        .to have_attributes(url: "https://gitlab.com/org/repo", semver: "~1.2", ref: nil)
      expect(described_class.parse("bitbucket:org/repo#^2.0"))
        .to have_attributes(url: "https://bitbucket.org/org/repo", semver: "^2.0", ref: nil)
    end

    it "does not interpret registry versions or tarball URLs as Git dependencies" do
      expect(described_class.parse("^2.0.0")).to be_nil
      expect(described_class.parse("https://example.com/demo.tgz")).to be_nil
    end
  end
end
