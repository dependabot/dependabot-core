# typed: false
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/bun/file_updater/bun_lockfile_updater"

RSpec.describe Dependabot::Bun::FileUpdater::BunLockfileUpdater do
  subject(:updater) do
    described_class.new(
      dependencies: [dependency],
      dependency_files: dependency_files,
      repo_contents_path: "/tmp/repo",
      credentials: []
    )
  end

  let(:dependency) do
    Dependabot::Dependency.new(
      name: "etag",
      version: "1.8.1",
      previous_version: "1.0.1",
      package_manager: "bun",
      requirements: [{ file: "../packages/remote/package.json", requirement: "^1.8.1", groups: [], source: nil }],
      previous_requirements: [
        { file: "../packages/remote/package.json", requirement: "^1.0.0", groups: [], source: nil }
      ]
    )
  end
  let(:bun_lock) do
    Dependabot::DependencyFile.new(
      name: "bun.lock",
      content: "{\"lockfileVersion\": 1, \"packages\": {}}",
      directory: "/app"
    )
  end
  let(:root_package_json) do
    Dependabot::DependencyFile.new(name: "package.json", content: '{"name":"app"}', directory: "/app")
  end
  let(:remote_package_json) do
    Dependabot::DependencyFile.new(
      name: "../packages/remote/package.json",
      content: '{"name":"remote","dependencies":{"etag":"^1.0.0"}}',
      directory: "/app"
    )
  end
  let(:dependency_files) { [bun_lock, root_package_json, remote_package_json] }

  before do
    allow(Dependabot::SharedHelpers).to receive(:in_a_temporary_repo_directory).and_yield
    allow(Dependabot::SharedHelpers).to receive(:with_git_configured).and_yield
    allow(Dependabot::Bun::Helpers).to receive(:run_bun_command)
    allow(File).to receive(:write)
    allow(FileUtils).to receive(:mkdir_p)
    allow(File).to receive(:read).with("bun.lock").and_return("{}")
  end

  describe "#updated_bun_lock_content" do
    it "does not target a manifest outside the job directory with --filter" do
      updater.updated_bun_lock_content(bun_lock)

      expect(Dependabot::Bun::Helpers).not_to have_received(:run_bun_command)
        .with(array_including("--filter"), any_args)
      expect(Dependabot::Bun::Helpers).to have_received(:run_bun_command)
        .with(["install", "etag@1.8.1", "--save-text-lockfile", "--ignore-scripts"], any_args)
    end

    context "when bun reports that a filter matched no workspace" do
      before do
        message = "error: No workspace packages matched the filter \"./apps/mobile\"\n"
        allow(Dependabot::Bun::Helpers).to receive(:run_bun_command).and_raise(
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: message, error_context: {})
        )
      end

      it "raises DependencyFileNotResolvable" do
        expect { updater.updated_bun_lock_content(bun_lock) }
          .to raise_error(Dependabot::DependencyFileNotResolvable, %r{matches "./apps/mobile"})
      end
    end
  end
end
