# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/go_modules/metadata_finder"
require "dependabot/go_modules/version"
require_common_spec "metadata_finders/shared_examples_for_metadata_finders"

RSpec.describe Dependabot::GoModules::MetadataFinder do
  subject(:finder) do
    described_class.new(dependency: dependency, credentials: credentials)
  end

  let(:source) { nil }
  let(:dependency_name) { "github.com/satori/go.uuid" }
  let(:credentials) do
    [{
      "type" => "git_source",
      "host" => "github.com",
      "username" => "x-access-token",
      "password" => "token"
    }]
  end
  let(:requirements) do
    [{
      file: "go.mod",
      requirement: "v2.1.0",
      groups: [],
      source: source
    }]
  end
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: "2.1.0",
      requirements: requirements,
      package_manager: "go_modules"
    )
  end

  it_behaves_like "a dependency metadata finder"

  describe "#source_url" do
    subject(:source_url) { finder.source_url }

    context "with no requirements (i.e., a subdependency)" do
      let(:requirements) { [] }

      it { is_expected.to eq("https://github.com/satori/go.uuid") }

      context "when dealing with a golang.org project" do
        let(:dependency_name) { "golang.org/x/text" }

        it { is_expected.to eq("https://github.com/golang/text") }
      end
    end

    context "with default requirements" do
      let(:source) do
        {
          type: "default",
          source: "github.com/alias/go.uuid"
        }
      end

      it { is_expected.to eq("https://github.com/satori/go.uuid") }
    end
  end

  describe "reading content from the module's repository" do
    let(:repo_api_url) { "https://api.github.com/repos/satori/go.uuid" }
    let(:json_headers) { { "Content-Type" => "application/json" } }

    before do
      allow(Dependabot::GoModules::PathConverter)
        .to receive(:git_url_for_path).and_return("https://github.com/satori/go.uuid")
      stub_request(:get, repo_api_url)
        .to_return(status: 200, body: { private: true }.to_json, headers: json_headers)
      stub_request(:get, %r{\A#{Regexp.escape(repo_api_url)}/})
        .to_return(status: 200, body: [].to_json, headers: json_headers)
      stub_request(:get, "https://github.com/satori/go.uuid.git/info/refs?service=git-upload-pack")
        .to_return(status: 404)
    end

    context "when the module path names the repository" do
      it "reads content without checking visibility" do
        finder.changelog_url
        expect(WebMock).not_to have_requested(:get, repo_api_url)
        expect(WebMock).to have_requested(:get, %r{\A#{Regexp.escape(repo_api_url)}/contents})
      end
    end

    context "when the module path names the repository with a .git suffix" do
      let(:dependency_name) { "github.com/satori/go.uuid.git/v2" }

      it "reads content without checking visibility" do
        finder.changelog_url
        expect(WebMock).not_to have_requested(:get, repo_api_url)
        expect(WebMock).to have_requested(:get, %r{\A#{Regexp.escape(repo_api_url)}/contents})
      end
    end

    context "when the module path names an Azure DevOps repository" do
      let(:dependency_name) { "dev.azure.com/org/project/repo.git" }
      let(:azure_repo_api_url) { "https://dev.azure.com/org/project/_apis/git/repositories/repo" }

      before do
        allow(Dependabot::GoModules::PathConverter)
          .to receive(:git_url_for_path).and_return("https://dev.azure.com/org/project/_git/repo")
        stub_request(:get, %r{\A#{Regexp.escape(azure_repo_api_url)}/})
          .to_return(status: 200, body: { objectId: "abc123", treeEntries: [] }.to_json, headers: json_headers)
        stub_request(:get, "https://dev.azure.com/org/project/_git/repo/info/refs?service=git-upload-pack")
          .to_return(status: 404)
      end

      it "reads content from the repository" do
        finder.changelog_url
        expect(WebMock).to have_requested(:get, "#{azure_repo_api_url}/items?path=/")
      end

      context "when the module path includes the _git segment" do
        let(:dependency_name) { "dev.azure.com/org/project/_git/repo.git" }

        it "reads content from the repository" do
          finder.changelog_url
          expect(WebMock).to have_requested(:get, "#{azure_repo_api_url}/items?path=/")
        end
      end
    end

    context "when the module path's host ends in .git" do
      let(:dependency_name) { "github.com.git/satori/go.uuid" }

      it "checks visibility before reading content" do
        finder.changelog_url
        expect(WebMock).to have_requested(:get, repo_api_url)
        expect(WebMock).not_to have_requested(:get, %r{\A#{Regexp.escape(repo_api_url)}/})
      end
    end

    context "when a vanity import path resolves to a private repository" do
      let(:dependency_name) { "example.com/uuid" }

      it "doesn't read content from it" do
        finder.changelog_url
        expect(WebMock).to have_requested(:get, repo_api_url)
        expect(WebMock).not_to have_requested(:get, %r{\A#{Regexp.escape(repo_api_url)}/})
      end
    end
  end
end
