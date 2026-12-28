# typed: false
# frozen_string_literal: true

require "spec_helper"
require "support/dummy_pkg_helpers"
require "support/dependency_file_helpers"

require "dependabot/dependency_change"
require "dependabot/dependency_snapshot"
require "dependabot/service"
require "dependabot/fetched_files"
require "dependabot/updater/error_handler"
require "dependabot/updater/operations/group_update_all_versions"
require "dependabot/updater/operations/create_group_update_pull_request"
require "dependabot/updater/operations/refresh_version_update_pull_request"
require "dependabot/updater/operations/update_all_versions"
require "dependabot/dependency_change_builder"
require "dependabot/notices"

require "dependabot/bundler"
require "dependabot/azure_pipelines"

RSpec.describe Dependabot::Updater::Operations::GroupUpdateAllVersions do
  include DependencyFileHelpers
  include DummyPkgHelpers

  subject(:perform) { group_update_all_versions.perform }

  let(:group_update_all_versions) do
    described_class.new(
      service: mock_service,
      job: job,
      dependency_snapshot: dependency_snapshot,
      error_handler: mock_error_handler
    )
  end

  let(:mock_service) do
    instance_double(
      Dependabot::Service,
      increment_metric: nil,
      record_update_job_error: nil,
      create_pull_request: nil,
      record_update_job_warning: nil,
      record_ecosystem_meta: nil,
      record_cooldown_meta: nil
    )
  end

  let(:mock_error_handler) { instance_double(Dependabot::Updater::ErrorHandler) }

  let(:job_definition) do
    job_definition_fixture("bundler/version_updates/pull_request_simple")
  end

  let(:job) do
    Dependabot::Job.new_update_job(
      job_id: "1558782000",
      job_definition:
    )
  end

  let(:dependency_snapshot) do
    Dependabot::DependencySnapshot.create_from_job_definition(
      job:,
      fetched_files:
    )
  end

  let(:fetched_files) do
    Dependabot::FetchedFiles.new(base_commit_sha: "mock-sha", dependency_files:)
  end

  let(:dependency_files) do
    original_bundler_files(fixture: "bundler_simple")
  end

  let(:dependency) do
    Dependabot::Dependency.new(
      name: "dummy-pkg-a",
      version: "4.0.0",
      requirements: [{
        file: "Gemfile",
        requirement: "~> 4.0.0",
        groups: ["default"],
        source: nil
      }],
      package_manager: "bundler",
      metadata: { all_versions: ["4.0.0"] }
    )
  end

  let(:mock_source) do
    instance_double(
      Dependabot::Source,
      directories: nil,
      directory: "/",
      repo: "test/repo",
      "directory=": nil,
      "directories=": nil
    )
  end

  let(:mock_source_with_multiple_dirs) do
    instance_double(
      Dependabot::Source,
      directories: ["/", "/subdir"],
      directory: "/",
      repo: "test/repo",
      "directory=": nil,
      "directories=": nil
    )
  end

  let(:mock_source_single_dir) do
    instance_double(
      Dependabot::Source,
      directories: nil,
      directory: "/single",
      repo: "test/repo",
      "directory=": nil,
      "directories=": nil
    )
  end

  let(:dependency_group) do
    instance_double(
      Dependabot::DependencyGroup,
      name: "dummy-group",
      dependencies: [dependency],
      rules: { "update-types" => ["all"] }
    )
  end

  context "with a task and a private image in an Azure pipeline" do
    let(:image_name) { "registry.example.com/team/postgres" }
    let(:pipeline_content) do
      <<~YAML
        container: {image: #{image_name}:16.4, endpoint: registry-connection}
        services:
          unchanged: {image: team/postgres:16.4, endpoint: registry-connection}
        steps:
          - task: Maven@3
      YAML
    end
    let(:dependency_files) do
      [Dependabot::DependencyFile.new(name: "azure-pipelines.yml", content: pipeline_content)]
    end
    let(:job_definition) do
      definition = super()
      definition.fetch("job").merge!(
        "package-manager" => "azure_pipelines",
        "existing-pull-requests" => [],
        "dependency-groups" => [{
          "name" => "pipeline", "rules" => { "patterns" => ["*"], "update-types" => %w(major minor) }
        }],
        "credentials-metadata" => [{
          "type" => "docker_registry", "registry" => "registry.example.com",
          "username" => "reader", "password" => "example-token"
        }]
      )
      definition.fetch("job").fetch("source")["directory"] = "/"
      definition
    end

    before do
      Dependabot::AzurePipelines::Package::PackageDetailsFetcher.clear_cache!
      tasks_api = "https://api.github.com/repos/microsoft/azure-pipelines-tasks"
      stub_request(:get, "#{tasks_api}/releases/latest").to_return(body: { tag_name: "v276" }.to_json)
      task_directories = %w(MavenV3 MavenV4).map { |path| { path: path, type: "tree" } }
      stub_request(:get, "#{tasks_api}/git/trees/v276:Tasks").to_return(body: { tree: task_directories }.to_json)
      [3, 4].each do |major|
        stub_request(:get, "https://raw.githubusercontent.com/microsoft/azure-pipelines-tasks/v276/Tasks/MavenV#{major}/task.json")
          .to_return(body: { name: "Maven", version: { Major: major, Minor: 276, Patch: 0 } }.to_json)
      end

      registry = "https://#{image_name.sub('/', '/v2/')}"
      stub_request(:get, "#{registry}/tags/list")
        .to_return(status: 401, headers: { "WWW-Authenticate" => 'Basic realm="registry"' })
      stub_request(:get, "#{registry}/tags/list")
        .with(basic_auth: %w(reader example-token))
        .to_return(body: { name: "team/postgres", tags: %w(16.4 16.5) }.to_json)
      stub_request(:head, "#{registry}/manifests/16.4")
        .to_return(headers: { "Content-Type" => "application/vnd.oci.image.manifest.v1+json" })
    end

    after { Dependabot::AzurePipelines::Package::PackageDetailsFetcher.clear_cache! }

    it "submits a grouped update changing both pins in the same file" do
      expect(mock_service).to receive(:create_pull_request) do |change, base_commit_sha|
        expect(base_commit_sha).to eq("mock-sha")
        expect(change.updated_dependencies.map { |dep| [dep.name, dep.version] })
          .to contain_exactly(%w(Maven 4), [image_name, "16.5"])
        expect(change.updated_dependency_files.map(&:content)).to eq(
          [pipeline_content.sub("#{image_name}:16.4", "#{image_name}:16.5").sub("Maven@3", "Maven@4")]
        )
      end

      perform
    end

    context "with no group configured" do
      let(:job_definition) do
        definition = super()
        definition.fetch("job")["dependency-groups"] = []
        definition
      end

      it "submits separate updates for the task and image from one job" do
        updated_contents = []
        allow(mock_service).to receive(:create_pull_request) do |change, _base_commit_sha|
          updated_contents.concat(change.updated_dependency_files.map(&:content))
        end

        perform

        expect(updated_contents).to contain_exactly(
          pipeline_content.sub("Maven@3", "Maven@4"),
          pipeline_content.sub("#{image_name}:16.4", "#{image_name}:16.5")
        )
      end
    end

    context "when refreshing an individual image pull request" do
      let(:job_definition) do
        definition = super()
        definition.fetch("job").merge!(
          "dependencies" => [image_name],
          "updating-a-pull-request" => true,
          "existing-pull-requests" => [[{ "dependency-name" => image_name, "dependency-version" => "16.5" }]]
        )
        definition
      end

      it "refreshes only the image pin without treating it as an Azure task" do
        expect(mock_service).to receive(:update_pull_request) do |change, _base_commit_sha|
          expect(change.updated_dependencies.map(&:name)).to eq([image_name])
          expect(change.updated_dependency_files.map(&:content))
            .to eq([pipeline_content.sub("#{image_name}:16.4", "#{image_name}:16.5")])
        end

        Dependabot::Updater::Operations::RefreshVersionUpdatePullRequest.new(
          service: mock_service, job: job, dependency_snapshot: dependency_snapshot, error_handler: mock_error_handler
        ).perform
      end
    end
  end

  describe ".applies_to?" do
    context "when job is multi-ecosystem update" do
      before do
        allow(job).to receive(:multi_ecosystem_update?).and_return(true)
      end

      it "returns true" do
        expect(described_class.applies_to?(job: job)).to be true
      end
    end

    context "when job is updating a pull request" do
      before do
        allow(job).to receive_messages(multi_ecosystem_update?: false, updating_a_pull_request?: true)
      end

      it "returns false" do
        expect(described_class.applies_to?(job: job)).to be false
      end
    end

    context "when job is security updates only" do
      before do
        allow(job).to receive_messages(
          multi_ecosystem_update?: false,
          updating_a_pull_request?: false,
          security_updates_only?: true
        )
      end

      context "with multiple dependencies" do
        before do
          allow(job).to receive(:dependencies).and_return([dependency, dependency])
        end

        it "returns true" do
          expect(described_class.applies_to?(job: job)).to be true
        end
      end

      context "with dependency groups that apply to security updates" do
        before do
          allow(job).to receive_messages(
            dependencies: [dependency],
            dependency_groups: [
              Dependabot::Job::DependencyGroupDefinition.from_hash({ "applies-to" => "security-updates" })
            ]
          )
        end

        it "returns true" do
          expect(described_class.applies_to?(job: job)).to be true
        end
      end

      context "with single dependency and no applicable groups" do
        before do
          allow(job).to receive_messages(
            dependencies: [dependency],
            dependency_groups: [
              Dependabot::Job::DependencyGroupDefinition.from_hash({ "applies-to" => "version-updates" })
            ]
          )
        end

        it "returns false" do
          expect(described_class.applies_to?(job: job)).to be false
        end
      end
    end

    context "when job is not security updates only" do
      before do
        allow(job).to receive_messages(
          multi_ecosystem_update?: false,
          updating_a_pull_request?: false,
          security_updates_only?: false
        )
      end

      it "returns true" do
        expect(described_class.applies_to?(job: job)).to be true
      end
    end
  end

  describe ".tag_name" do
    it "returns the correct tag name" do
      expect(described_class.tag_name).to eq(:group_update_all_versions)
    end
  end

  describe "#perform" do
    let(:mock_create_group_update) do
      instance_double(Dependabot::Updater::Operations::CreateGroupUpdatePullRequest)
    end

    let(:mock_update_all_versions) do
      instance_double(Dependabot::Updater::Operations::UpdateAllVersions)
    end

    let(:mock_dependency_change) do
      instance_double(Dependabot::DependencyChange)
    end

    before do
      allow(Dependabot::Updater::Operations::CreateGroupUpdatePullRequest)
        .to receive(:new).and_return(mock_create_group_update)
      allow(Dependabot::Updater::Operations::UpdateAllVersions)
        .to receive(:new).and_return(mock_update_all_versions)
      allow(mock_create_group_update).to receive(:perform).and_return(mock_dependency_change)
      allow(mock_update_all_versions).to receive(:perform)
    end

    context "when there are dependency groups" do
      before do
        allow(dependency_snapshot).to receive(:groups).and_return([dependency_group])
        allow(dependency_snapshot).to receive(:mark_group_handled)
        allow(job).to receive_messages(
          existing_group_pull_requests: [],
          multi_ecosystem_update?: false,
          source: mock_source
        )
        allow(dependency_snapshot).to receive(:current_directory=)
        allow(dependency_snapshot).to receive_messages(dependencies: [dependency], ungrouped_dependencies: [dependency])
      end

      it "runs grouped dependency updates" do
        allow(mock_create_group_update).to receive(:perform).and_return(mock_dependency_change)

        perform

        expect(mock_create_group_update).to have_received(:perform)
      end

      context "when PR already exists for dependency group" do
        before do
          allow(job).to receive(:existing_group_pull_requests).and_return(
            [
              { "dependency-group-name" => "dummy-group", "pr_number" => 123 }
            ].map { |pr| Dependabot::Job::ExistingGroupPullRequest.from_hash(pr) }
          )
        end

        it "skips the group and marks it as handled" do
          expect(mock_create_group_update).not_to receive(:perform)
          expect(dependency_snapshot).to receive(:mark_group_handled).with(dependency_group)
          perform
        end

        it "logs the PR number when it exists" do
          allow(Dependabot.logger).to receive(:info).and_call_original
          expect(Dependabot.logger).to receive(:info).once
                                                     .with("Detected existing pull request #123 for the dependency group 'dummy-group'.") # rubocop:disable Layout/LineLength
          perform
        end
      end

      context "when PR exists for same group but different directory" do
        before do
          allow(job).to receive_messages(
            existing_group_pull_requests: [
              {
                "dependency-group-name" => "dummy-group",
                "pr_number" => 123,
                "dependencies" => [
                  {
                    "dependency-name" => "rollup",
                    "dependency-version" => "2.79.2",
                    "directory" => "/packages/corelib"
                  }
                ]
              }
            ].map { |pr| Dependabot::Job::ExistingGroupPullRequest.from_hash(pr) },
            source: mock_source
          )
          allow(mock_source).to receive(:directory).and_return("/")
        end

        it "creates a new PR for the different directory" do
          allow(mock_create_group_update).to receive(:perform).and_return(mock_dependency_change)
          expect(mock_create_group_update).to receive(:perform)
          expect(dependency_snapshot).not_to receive(:mark_group_handled).with(dependency_group)
          perform
        end
      end

      context "when PR exists for same group and same directory" do
        before do
          allow(job).to receive_messages(
            existing_group_pull_requests: [
              {
                "dependency-group-name" => "dummy-group",
                "pr_number" => 123,
                "dependencies" => [
                  {
                    "dependency-name" => "rollup",
                    "dependency-version" => "2.79.2",
                    "directory" => "/"
                  }
                ]
              }
            ].map { |pr| Dependabot::Job::ExistingGroupPullRequest.from_hash(pr) },
            source: mock_source
          )
          allow(mock_source).to receive(:directory).and_return("/")
        end

        it "skips creating a new PR" do
          expect(mock_create_group_update).not_to receive(:perform)
          expect(dependency_snapshot).to receive(:mark_group_handled).with(dependency_group)
          perform
        end
      end

      context "when PR covers a subset of the job's directories" do
        before do
          allow(job).to receive_messages(
            existing_group_pull_requests: [
              {
                "dependency-group-name" => "dummy-group",
                "pr_number" => 123,
                "dependencies" => [
                  {
                    "dependency-name" => "rollup",
                    "dependency-version" => "2.79.2",
                    "directory" => "/"
                  }
                ]
              }
            ].map { |pr| Dependabot::Job::ExistingGroupPullRequest.from_hash(pr) },
            source: mock_source_with_multiple_dirs
          )
        end

        it "skips creating a new PR" do
          expect(mock_create_group_update).not_to receive(:perform)
          expect(dependency_snapshot).to receive(:mark_group_handled).with(dependency_group)
          perform
        end
      end

      context "when PR covers directories outside the job's directories" do
        before do
          allow(job).to receive_messages(
            existing_group_pull_requests: [
              {
                "dependency-group-name" => "dummy-group",
                "pr_number" => 123,
                "dependencies" => [
                  {
                    "dependency-name" => "rollup",
                    "dependency-version" => "2.79.2",
                    "directory" => "/"
                  },
                  {
                    "dependency-name" => "rollup",
                    "dependency-version" => "2.79.2",
                    "directory" => "/packages/corelib"
                  }
                ]
              }
            ].map { |pr| Dependabot::Job::ExistingGroupPullRequest.from_hash(pr) },
            source: mock_source
          )
          allow(mock_source).to receive(:directory).and_return("/")
        end

        it "creates a new PR" do
          allow(mock_create_group_update).to receive(:perform).and_return(mock_dependency_change)
          expect(mock_create_group_update).to receive(:perform)
          expect(dependency_snapshot).not_to receive(:mark_group_handled).with(dependency_group)
          perform
        end
      end

      context "when existing PR has no directory info" do
        before do
          allow(job).to receive_messages(
            existing_group_pull_requests: [
              {
                "dependency-group-name" => "dummy-group",
                "pr_number" => 123,
                "dependencies" => [
                  { "dependency-name" => "rollup", "dependency-version" => "2.79.2" }
                ]
              }
            ].map { |pr| Dependabot::Job::ExistingGroupPullRequest.from_hash(pr) },
            source: mock_source
          )
          allow(mock_source).to receive(:directory).and_return("/")
        end

        it "treats the existing PR as a match" do
          expect(mock_create_group_update).not_to receive(:perform)
          expect(dependency_snapshot).to receive(:mark_group_handled).with(dependency_group)
          perform
        end
      end

      context "when group update fails" do
        before do
          allow(mock_create_group_update).to receive(:perform).and_return(nil)
        end

        it "marks the group as handled" do
          expect(dependency_snapshot).to receive(:mark_group_handled).with(dependency_group)
          perform
        end
      end
    end

    context "when there are no dependency groups" do
      before do
        allow(job).to receive_messages(multi_ecosystem_update?: false, source: mock_source)
        allow(dependency_snapshot).to receive(:current_directory=)
        allow(dependency_snapshot).to receive_messages(
          groups: [],
          dependencies: [dependency],
          ungrouped_dependencies: [dependency]
        )
      end

      it "runs ungrouped dependency updates" do
        expect(mock_update_all_versions).to receive(:perform)
        perform
      end
    end

    context "when job is multi-ecosystem update" do
      before do
        allow(dependency_snapshot).to receive(:groups).and_return([dependency_group])
        allow(dependency_snapshot).to receive(:mark_group_handled)
        allow(job).to receive_messages(existing_group_pull_requests: [], multi_ecosystem_update?: true)
      end

      it "does not run ungrouped dependency updates" do
        expect(mock_update_all_versions).not_to receive(:perform)
        perform
      end
    end

    context "with multiple directories" do
      before do
        allow(job).to receive_messages(multi_ecosystem_update?: false, source: mock_source_with_multiple_dirs)
        allow(dependency_snapshot).to receive(:current_directory=)
        allow(dependency_snapshot).to receive_messages(
          groups: [],
          dependencies: [dependency],
          ungrouped_dependencies: [dependency]
        )
      end

      it "processes each directory" do
        expect(dependency_snapshot).to receive(:current_directory=).with("/")
        expect(dependency_snapshot).to receive(:current_directory=).with("/subdir")
        expect(mock_update_all_versions).to receive(:perform).twice
        perform
      end
    end

    context "when directory has no dependencies" do
      before do
        allow(job).to receive_messages(multi_ecosystem_update?: false, source: mock_source)
        allow(dependency_snapshot).to receive(:current_directory=)
        allow(dependency_snapshot).to receive_messages(groups: [], dependencies: [])
      end

      it "skips the directory" do
        expect(mock_update_all_versions).not_to receive(:perform)
        perform
      end
    end

    context "when directory has no ungrouped dependencies" do
      before do
        allow(job).to receive_messages(multi_ecosystem_update?: false, source: mock_source)
        allow(dependency_snapshot).to receive(:current_directory=)
        allow(dependency_snapshot).to receive_messages(
          groups: [],
          dependencies: [dependency],
          ungrouped_dependencies: []
        )
      end

      it "skips the directory and logs a message" do
        expect(Dependabot.logger).to receive(:info)
          .with("Found no dependencies to update after filtering allowed updates in /")
        expect(mock_update_all_versions).not_to receive(:perform)
        perform
      end
    end
  end
end
