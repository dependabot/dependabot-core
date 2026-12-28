# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/credential"
require "dependabot/dependency"
require "dependabot/azure_pipelines/metadata_finder"
require "dependabot/azure_pipelines/package/package_details_fetcher"
require_common_spec "metadata_finders/shared_examples_for_metadata_finders"

RSpec.describe Dependabot::AzurePipelines::MetadataFinder do
  subject(:finder) { described_class.new(dependency: dependency, credentials: credentials) }

  let(:credentials) do
    [Dependabot::Credential.new(
      "type" => "git_source",
      "host" => "github.com",
      "username" => "x-access-token",
      "password" => "token"
    )]
  end
  let(:dependency) do
    Dependabot::Dependency.new(
      name: name,
      version: version,
      package_manager: "azure_pipelines",
      requirements: [{ requirement: version, file: "azure-pipelines.yml", source: nil, groups: [] }]
    )
  end
  let(:name) { "Maven" }
  let(:version) { "4" }

  let(:api_url) { "https://api.github.com/repos/microsoft/azure-pipelines-tasks" }
  let(:raw_url) { "https://raw.githubusercontent.com/microsoft/azure-pipelines-tasks/v276/Tasks" }

  before do
    Dependabot::AzurePipelines::Package::PackageDetailsFetcher.clear_cache!

    stub_request(:get, "#{api_url}/releases/latest")
      .to_return(status: 200, body: fixture("github", "releases_latest.json"))
    stub_request(:get, "#{api_url}/git/trees/v276:Tasks")
      .to_return(status: 200, body: fixture("github", "tasks_tree.json"))

    %w(2 3 4).each do |major|
      stub_request(:get, "#{raw_url}/MavenV#{major}/task.json")
        .to_return(status: 200, body: fixture("github", "maven_v#{major}_task.json"))
    end
  end

  it_behaves_like "a dependency metadata finder"

  describe "#source_url" do
    it "points at the directory the task is developed in" do
      expect(finder.source_url)
        .to eq("https://github.com/microsoft/azure-pipelines-tasks/tree/HEAD/Tasks/MavenV4")
    end

    context "when the task is not one Microsoft ships" do
      let(:name) { "SonarQubePrepare" }
      let(:version) { "7" }

      it "offers no source" do
        expect(finder.source_url).to be_nil
      end
    end

    context "when the task was installed from a Marketplace extension" do
      let(:name) { "ThirdPartyTask" }
      let(:version) { "7.4.0" }
      let(:credentials) do
        [Dependabot::Credential.new("type" => "azure_devops_organization", "url" => "https://dev.azure.com/example")]
      end
      let(:query_url) { "https://marketplace.visualstudio.com/_apis/public/gallery/extensionquery" }
      let(:repository_url) { "https://github.com/publisher/original.git" }
      let(:repository_key) { "Microsoft.VisualStudio.Services.Links.GitHub" }
      let(:support_property) do
        { "key" => "Microsoft.VisualStudio.Services.Links.Support", "value" => "https://github.com/other/help/issues" }
      end
      let(:older_properties) do
        [support_property, { "key" => repository_key, "value" => repository_url }]
      end
      let(:query_response) do
        newer_versions = { "4.0.0" => "https://github.com/new/ext", "3.2.0" => "https://github.com/next/ext" }
        versions = newer_versions.map do |version, url|
          { "version" => version, "properties" => [{ "key" => repository_key, "value" => url }] }
        end
        versions << { "version" => "2.1.0", "properties" => older_properties }
        JSON.dump(
          "results" => [{ "extensions" => [{ "versions" => versions }] }]
        )
      end

      before do
        area = Dependabot::AzurePipelines::Package::ResourceAreaClient
        area_url = "https://dev.azure.com/example/_apis/resourceareas/" \
                   "#{area::DISTRIBUTED_TASKS_ID}?api-version=#{area::API_VERSION}"
        stub_request(:get, area_url)
          .to_return(status: 200, body: JSON.dump("locationUrl" => "https://dev.azure.com/example/"))
        stub_request(:get, area::GLOBAL_RESOURCE_AREA_URL)
          .to_return(status: 200, body: JSON.dump("locationUrl" => "https://marketplace.visualstudio.com/"))

        tasks = [[8, 0, "4.0.0"], [7, 1, "3.2.0"], [7, 0, "2.1.0"]].map do |major, patch, contribution_version|
          {
            "name" => name,
            "id" => "31c75bbb-bcdf-4706-8d7c-4da6a1959bc2",
            "version" => { "major" => major, "minor" => major == 7 ? 4 : 0, "patch" => patch },
            "contributionIdentifier" => "publisher.extension.task",
            "contributionVersion" => contribution_version
          }
        end
        stub_request(:get, "https://dev.azure.com/example/_apis/distributedtask/tasks?allversions=true&api-version=7.1")
          .to_return(status: 200, body: JSON.dump("value" => tasks))
        stub_request(:post, query_url)
          .with do |request|
            query = JSON.parse(request.body)
            query.dig("filters", 0, "criteria", 0, "value") == "publisher.extension" &&
              query["flags"] == 17 &&
              !request.headers.key?("Authorization")
          end
          .to_return(status: 200, body: query_response)
      end

      it "links to the repository declared by the contributing extension version" do
        expect(finder.source_url).to eq("https://github.com/publisher/original")
      end

      context "when the task is pinned to a major version" do
        let(:version) { "7" }

        it "uses the newest task definition within that major" do
          expect(finder.source_url).to eq("https://github.com/next/ext")
        end
      end

      context "when the manifest only declares a support link" do
        let(:older_properties) { [support_property] }

        it "does not substitute a support link or a newer extension's repository" do
          expect(finder.source_url).to be_nil
        end
      end

      context "when the manifest declares a repository on GitLab" do
        let(:repository_url) { "https://gitlab.com/publisher/group/subgroup/project.git" }

        it "preserves the complete repository path" do
          expect(finder.source_url).to eq("https://gitlab.com/publisher/group/subgroup/project")
        end
      end

      context "when the manifest URL is not on a supported repository host" do
        let(:repository_url) { "https://publisher.example/github.com/publisher/repository" }

        it "does not infer a repository from the path or probe the given host" do
          expect(finder.source_url).to be_nil
        end
      end

      context "when the Marketplace rejects the optional metadata request" do
        before { stub_request(:post, query_url).to_return(status: 403) }

        it "omits the source without failing the update" do
          expect(finder.source_url).to be_nil
        end
      end
    end
  end
end
