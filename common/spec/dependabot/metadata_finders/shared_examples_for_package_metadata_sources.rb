# typed: false
# frozen_string_literal: true

# Sorbet types the shared example block parameters below as nil.

require "spec_helper"
require "dependabot/dependency"
require "dependabot/metadata_finders/base"
require "dependabot/source"

# For finders whose source can come either from package metadata (e.g. a
# registry listing) or from the manifest of the repository being updated.
# The source lookup is stubbed so each finder's own
# `source_from_package_metadata?` decides whether content is read.
RSpec.shared_examples "a metadata finder with package metadata and manifest sources" do |
  package_manager:, package_metadata_source:, manifest_source:, dependency_name: "example-package"
|
  let(:github_source) { Dependabot::Source.new(provider: "github", repo: "example-org/example-package") }
  let(:gitlab_source) { Dependabot::Source.new(provider: "gitlab", repo: "example-org/example-package") }
  let(:github_repo_api_url) { "https://api.github.com/repos/example-org/example-package" }
  let(:gitlab_api_url) { %r{\Ahttps://gitlab\.com/api/v4/projects/example-org%2Fexample-package} }
  let(:json_headers) { { "Content-Type" => "application/json" } }
  let(:requirement_source) { package_metadata_source }
  let(:content_source) { github_source }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: "2.0.0",
      previous_version: "1.0.0",
      requirements: [{ file: "manifest", requirement: nil, groups: [], source: requirement_source }],
      previous_requirements: [{ file: "manifest", requirement: nil, groups: [], source: requirement_source }],
      package_manager: package_manager
    )
  end
  let(:content_finder) { described_class.new(dependency: dependency, credentials: []) }

  before do
    allow(content_finder).to receive_messages(look_up_source: content_source, suggested_changelog_url: nil)
    stub_request(:get, github_repo_api_url)
      .to_return(status: 200, body: { private: true }.to_json, headers: json_headers)
    stub_request(:get, %r{\A#{Regexp.escape(github_repo_api_url)}/})
      .to_return(status: 200, body: [].to_json, headers: json_headers)
    stub_request(:get, %r{\Ahttps://github\.com/example-org/example-package(\.git)?/info/refs})
      .to_return(status: 404)
    stub_request(:get, gitlab_api_url)
      .to_return(status: 200, body: { default_branch: "main" }.to_json, headers: json_headers)
    stub_request(:get, %r{\Ahttps://gitlab\.com/api/v4/projects/example-org%2Fexample-package/})
      .to_return(status: 200, body: [].to_json, headers: json_headers)
    stub_request(:get, %r{\Ahttps://gitlab\.com/example-org/example-package(\.git)?/info/refs})
      .to_return(status: 404)
  end

  context "when package metadata names a private GitHub repository" do
    it "doesn't read content from it" do
      content_finder.upgrade_guide_url
      expect(WebMock).to have_requested(:get, github_repo_api_url)
      expect(WebMock).not_to have_requested(:get, %r{\A#{Regexp.escape(github_repo_api_url)}/})
    end
  end

  context "when package metadata names a repository outside github.com" do
    let(:content_source) { gitlab_source }

    it "doesn't read content from it" do
      content_finder.upgrade_guide_url
      expect(WebMock).not_to have_requested(:get, gitlab_api_url)
    end
  end

  context "when the manifest names a GitHub repository" do
    let(:requirement_source) { manifest_source }

    it "reads content without checking visibility" do
      content_finder.upgrade_guide_url
      expect(WebMock).not_to have_requested(:get, github_repo_api_url)
      expect(WebMock).to have_requested(:get, %r{\A#{Regexp.escape(github_repo_api_url)}/contents})
    end
  end

  context "when the manifest names a repository outside github.com" do
    let(:requirement_source) { manifest_source }
    let(:content_source) { gitlab_source }

    it "reads content from it" do
      content_finder.upgrade_guide_url
      expect(WebMock).to have_requested(:get, gitlab_api_url).at_least_once
    end
  end
end
