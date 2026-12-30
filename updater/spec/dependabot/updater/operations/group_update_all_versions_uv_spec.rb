# typed: false
# frozen_string_literal: true

require "spec_helper"

require "dependabot/dependency_snapshot"
require "dependabot/fetched_files"
require "dependabot/job"
require "dependabot/service"
require "dependabot/updater/error_handler"
require "dependabot/updater/operations/group_update_all_versions"
require "dependabot/uv"

RSpec.describe Dependabot::Updater::Operations::GroupUpdateAllVersions,
               skip: !defined?(Dependabot::Uv::FileParser) do
  subject(:perform) do
    described_class.new(service: service, job: job, dependency_snapshot: snapshot, error_handler: error_handler).perform
  end

  let(:service) do
    instance_double(
      Dependabot::Service,
      create_pull_request: nil,
      increment_metric: nil,
      record_ecosystem_meta: nil,
      record_cooldown_meta: nil
    )
  end
  let(:error_handler) { instance_double(Dependabot::Updater::ErrorHandler) }
  let(:group_rule) { { "name" => "uv-transitive", "rules" => { "dependency-type" => "indirect" } } }
  let(:group_rules) { [group_rule] }
  let(:allowed_type) { "all" }
  let(:source_definition) { { "provider" => "github", "repo" => "test/uv", "directory" => "/" } }
  let(:allowed_updates) { [{ "dependency-type" => allowed_type, "update-type" => "all" }] }
  let(:job) do
    Dependabot::Job.new_update_job(
      job_id: "1",
      job_definition: {
        "job" => {
          "package-manager" => "uv",
          "source" => source_definition,
          "allowed-updates" => allowed_updates,
          "dependency-groups" => group_rules,
          "dependencies" => nil,
          "existing-pull-requests" => [],
          "ignore-conditions" => [],
          "requirements-update-strategy" => nil,
          "security-advisories" => [],
          "security-updates-only" => false,
          "update-subdependencies" => true,
          "updating-a-pull-request" => false,
          "lockfile-only" => true
        }
      }
    )
  end

  let(:manifest) do
    <<~TOML
      [project]
      name = "example"
      version = "0.1.0"
      requires-python = ">=3.12"
      dependencies = ["direct-package>=1"]
    TOML
  end

  let(:lockfile) do
    <<~TOML
      version = 1
      requires-python = ">=3.12"

      [[package]]
      name = "direct-package"
      version = "1.0.0"
      source = { registry = "https://pypi.org/simple" }
      dependencies = [{ name = "transitive-one" }, { name = "transitive-two" }]

      [[package]]
      name = "transitive-one"
      version = "1.0.0"
      source = { registry = "https://pypi.org/simple" }

      [[package]]
      name = "transitive-two"
      version = "1.0.0"
      source = { registry = "https://pypi.org/simple" }
    TOML
  end

  let(:dependency_files) do
    [
      Dependabot::DependencyFile.new(name: "pyproject.toml", content: manifest, directory: "/"),
      Dependabot::DependencyFile.new(name: "uv.lock", content: lockfile, directory: "/")
    ]
  end
  let(:snapshot) do
    fetched_files = Dependabot::FetchedFiles.new(base_commit_sha: "base-sha", dependency_files: dependency_files)
    Dependabot::DependencySnapshot.create_from_job_definition(job: job, fetched_files: fetched_files)
  end

  before do
    # Stub the Python helper and toolchain probes, not the Ruby parser or the lockfile.
    allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess) do |function:, args:, **|
      raise "Unexpected helper function: #{function}" unless function == "parse_pep621_pep735_dependencies"

      manifest_content = File.read(args.first)
      dependency_name = if manifest_content.include?("dummy-pkg-a")
                          "dummy-pkg-a"
                        elsif manifest_content.include?("dummy-pkg-b")
                          "dummy-pkg-b"
                        else
                          "direct-package"
                        end
      [{ "name" => dependency_name, "file" => args.first, "requirement" => ">=1",
         "extras" => [], "requirement_type" => "project" }]
    end
    allow(Dependabot::Uv::FileParser).to receive(:new).and_wrap_original do |constructor, **args|
      constructor.call(**args).tap { |parser| allow(parser).to receive(:ecosystem).and_return(nil) }
    end

    # Simulate the registry and uv resolver, but exercise the updater and file selection.
    allow(Dependabot::Uv::LanguageVersionManager).to receive(:new).and_wrap_original do |constructor, **args|
      constructor.call(**args).tap { |manager| allow(manager).to receive(:install_required_python) }
    end
    allow(Dependabot::Uv::UpdateChecker).to receive(:new).and_wrap_original do |constructor, **args|
      version = Dependabot::Uv::Version.new("1.1.0")
      constructor.call(**args).tap do |checker|
        allow(checker).to receive_messages(
          latest_version: version,
          latest_resolvable_version_with_no_unlock: version,
          requirements_unlocked_or_can_be?: false
        )
      end
    end
    allow(Dependabot::Uv::FileUpdater::LockFileUpdater).to receive(:new).and_wrap_original do |constructor, **args|
      dependency = args.fetch(:dependencies).first
      content = args.fetch(:dependency_files).find { |file| file.name == "uv.lock" }.content
      updated = content.sub(
        "name = \"#{dependency.name}\"\nversion = \"1.0.0\"",
        "name = \"#{dependency.name}\"\nversion = \"#{dependency.version}\""
      )
      constructor.call(**args).tap do |updater|
        allow(updater).to receive(:updated_lockfile_content_for).and_return(updated)
      end
    end
  end

  it "creates one lockfile-only transitive PR and a separate direct PR" do
    perform

    expect(service).to have_received(:create_pull_request).with(
      have_attributes(
        dependency_group: have_attributes(name: "uv-transitive"),
        updated_dependencies: contain_exactly(
          have_attributes(name: "transitive-one", version: "1.1.0"),
          have_attributes(name: "transitive-two", version: "1.1.0")
        ),
        updated_dependency_files: contain_exactly(
          have_attributes(
            name: "uv.lock",
            content: include(
              "name = \"transitive-one\"\nversion = \"1.1.0\"",
              "name = \"transitive-two\"\nversion = \"1.1.0\"",
              "name = \"direct-package\"\nversion = \"1.0.0\""
            )
          )
        )
      ),
      "base-sha"
    ).once
    expect(service).to have_received(:create_pull_request).with(
      have_attributes(
        dependency_group: nil,
        updated_dependencies: contain_exactly(have_attributes(name: "direct-package"))
      ),
      "base-sha"
    ).once
    expect(service).to have_received(:create_pull_request).twice
  end

  context "when another group matches an indirect dependency first" do
    let(:group_rules) do
      [{ "name" => "first", "rules" => { "patterns" => ["transitive-one"] } }, group_rule]
    end

    it "only targets the shared dependency in the first group's PR" do
      perform

      expect(service).to have_received(:create_pull_request).with(
        have_attributes(
          dependency_group: have_attributes(name: "first"),
          updated_dependencies: contain_exactly(have_attributes(name: "transitive-one"))
        ),
        "base-sha"
      ).once
      expect(service).to have_received(:create_pull_request).with(
        have_attributes(
          dependency_group: have_attributes(name: "uv-transitive"),
          updated_dependencies: contain_exactly(have_attributes(name: "transitive-two"))
        ),
        "base-sha"
      ).once
    end
  end

  context "when the job only allows direct updates" do
    let(:allowed_type) { "direct" }

    it "does not make indirect dependencies eligible through the group rule" do
      expect(snapshot.groups.flat_map(&:dependencies)).to be_empty
      expect(snapshot.ungrouped_dependencies.map(&:name)).to eq(["direct-package"])
    end
  end

  context "when the same package is indirect in one directory and direct in another" do
    let(:source_definition) do
      { "provider" => "github", "repo" => "test/uv", "directories" => ["/foo", "/bar"] }
    end
    let(:allowed_updates) do
      [{ "dependency-type" => "all", "dependency-name" => "dummy-pkg-a", "update-type" => "all" }]
    end
    let(:dependency_files) do
      [
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML,
            [project]
            name = "foo"
            version = "0.1.0"
            requires-python = ">=3.12"
            dependencies = ["dummy-pkg-a>=1"]
          TOML
          directory: "/foo"
        ),
        Dependabot::DependencyFile.new(
          name: "uv.lock",
          content: <<~TOML,
            version = 1
            requires-python = ">=3.12"
            [[package]]
            name = "foo"
            version = "0.1.0"
            source = { virtual = "." }
            dependencies = [{ name = "dummy-pkg-a" }]
            [[package]]
            name = "dummy-pkg-a"
            version = "1.0.0"
            source = { registry = "https://pypi.org/simple" }
          TOML
          directory: "/foo"
        ),
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML,
            [project]
            name = "bar"
            version = "0.1.0"
            requires-python = ">=3.12"
            dependencies = ["dummy-pkg-b>=1"]
          TOML
          directory: "/bar"
        ),
        Dependabot::DependencyFile.new(
          name: "uv.lock",
          content: <<~TOML,
            version = 1
            requires-python = ">=3.12"
            [[package]]
            name = "bar"
            version = "0.1.0"
            source = { virtual = "." }
            dependencies = [{ name = "dummy-pkg-b" }]
            [[package]]
            name = "dummy-pkg-b"
            version = "1.0.0"
            source = { registry = "https://pypi.org/simple" }
            dependencies = [{ name = "dummy-pkg-a" }]
            [[package]]
            name = "dummy-pkg-a"
            version = "1.0.0"
            source = { registry = "https://pypi.org/simple" }
          TOML
          directory: "/bar"
        )
      ]
    end

    it "keeps the indirect update in the group PR and the direct update individual" do
      perform

      expect(service).to have_received(:create_pull_request).with(
        have_attributes(
          dependency_group: have_attributes(name: "uv-transitive"),
          updated_dependencies: contain_exactly(have_attributes(name: "dummy-pkg-a")),
          updated_dependency_files: contain_exactly(have_attributes(name: "uv.lock", directory: "/bar"))
        ),
        "base-sha"
      ).once
      expect(service).to have_received(:create_pull_request).with(
        have_attributes(
          dependency_group: nil,
          updated_dependencies: contain_exactly(have_attributes(name: "dummy-pkg-a")),
          updated_dependency_files: contain_exactly(have_attributes(name: "uv.lock", directory: "/foo"))
        ),
        "base-sha"
      ).once
      expect(service).to have_received(:create_pull_request).twice
    end
  end
end
