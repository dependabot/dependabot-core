# typed: false
# frozen_string_literal: true

# Sorbet cannot resolve the child-context-only dependency fixture.

require "spec_helper"
require "dependabot/dependency"
require "dependabot/swift/metadata_finder"
require "dependabot/swift/version"
require_common_spec "metadata_finders/shared_examples_for_metadata_finders"
require_common_spec "metadata_finders/shared_examples_for_package_metadata_sources"

RSpec.describe Dependabot::Swift::MetadataFinder do
  let(:finder) do
    described_class.new(dependency: dependency, credentials: credentials)
  end
  let(:credentials) do
    [{
      "type" => "git_source",
      "host" => "github.com",
      "username" => "x-access-token",
      "password" => "token"
    }]
  end

  it_behaves_like "a dependency metadata finder"

  describe "#source_url" do
    context "with a direct dependency" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "reactiveswift",
          version: "7.1.1",
          requirements: [{
            file: "package.swfit",
            requirement: "= 7.1.1",
            groups: [],
            source: {
              "type" => "git",
              "url" => "https://github.com/reactivecocoa/reactiveswift",
              "ref" => "7.1.1",
              "branch" => nil
            }
          }],
          package_manager: "swift"
        )
      end

      it "returns the correct source URL" do
        expect(finder.source_url).to eq "https://github.com/reactivecocoa/reactiveswift"
      end
    end

    context "with an indirect dependency" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "reactiveswift",
          version: "7.1.1",
          requirements: [],
          subdependency_metadata: [
            {
              source: {
                "type" => "git",
                "url" => "https://github.com/reactivecocoa/reactiveswift",
                "ref" => "7.1.1",
                "branch" => nil
              }
            }
          ],
          package_manager: "swift"
        )
      end

      it "returns the correct source URL" do
        expect(finder.source_url).to eq "https://github.com/reactivecocoa/reactiveswift"
      end
    end
  end

  describe "#releases_url" do
    let(:repo_api_url) { "https://api.github.com/repos/example-org/example-package" }
    let(:json_headers) { { "Content-Type" => "application/json" } }
    let(:source) do
      { type: "git", url: "https://github.com/example-org/example-package", ref: "1.0.0", branch: nil }
    end
    let(:requirements) { [{ file: requirement_file, requirement: "= 1.0.0", groups: [], source: source }] }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "github.com/example-org/example-package",
        version: "1.0.0",
        requirements: requirements,
        subdependency_metadata: requirements.empty? ? [{ source: source }] : nil,
        package_manager: "swift"
      )
    end

    before do
      stub_request(:get, repo_api_url)
        .to_return(status: 200, body: { private: true }.to_json, headers: json_headers)
      stub_request(:get, "#{repo_api_url}/releases?per_page=100")
        .to_return(status: 200, body: [{ tag_name: "1.0.0" }].to_json, headers: json_headers)
    end

    shared_examples "reading releases without checking visibility" do
      it "reads releases without checking visibility" do
        expect(finder.releases_url).to eq("https://github.com/example-org/example-package/releases")
        expect(WebMock).not_to have_requested(:get, repo_api_url)
      end
    end

    shared_examples "not reading releases from a private repository" do
      it "doesn't read releases from a private repository" do
        expect(finder.releases_url).to be_nil
        expect(WebMock).to have_requested(:get, repo_api_url)
        expect(WebMock).not_to have_requested(:get, "#{repo_api_url}/releases?per_page=100")
      end
    end

    context "when Package.swift declares the package" do
      let(:requirement_file) { "Package.swift" }

      it_behaves_like "reading releases without checking visibility"
    end

    context "when the Xcode project declares the package" do
      let(:requirement_file) { "App.xcodeproj/project.pbxproj" }

      it_behaves_like "reading releases without checking visibility"
    end

    context "when the package is only pinned in Package.resolved" do
      let(:requirement_file) { "App.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" }

      it_behaves_like "not reading releases from a private repository"
    end

    context "when the package is an indirect dependency" do
      let(:requirements) { [] }

      it_behaves_like "not reading releases from a private repository"
    end
  end

  it_behaves_like "a metadata finder with package metadata and manifest sources",
                  package_manager: "swift",
                  package_metadata_source: { type: "registry" },
                  manifest_source: {
                    type: "git",
                    url: "https://github.com/example-org/example-package",
                    branch: nil,
                    ref: "main"
                  }
end
