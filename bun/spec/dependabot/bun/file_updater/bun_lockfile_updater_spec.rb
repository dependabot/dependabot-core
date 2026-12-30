# typed: true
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

  let(:remote_manifest_name) { "../packages/remote/package.json" }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: "etag",
      version: "1.8.1",
      previous_version: "1.0.1",
      package_manager: "bun",
      requirements: [{ file: remote_manifest_name, requirement: "^1.0.0", groups: [], source: nil }],
      previous_requirements: [{ file: remote_manifest_name, requirement: "^1.0.0", groups: [], source: nil }]
    )
  end
  let(:bun_lock_name) { "bun.lock" }
  let(:bun_lock) do
    Dependabot::DependencyFile.new(
      name: bun_lock_name,
      content: "{\"lockfileVersion\": 1, \"packages\": {}}",
      directory: "/app"
    )
  end
  let(:root_package_json_content) { '{"name":"app"}' }
  let(:root_package_json) do
    Dependabot::DependencyFile.new(name: "package.json", content: root_package_json_content, directory: "/app")
  end
  let(:remote_package_json) do
    Dependabot::DependencyFile.new(
      name: remote_manifest_name,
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
    allow(File).to receive(:read).with(bun_lock_name).and_return("{}")
  end

  describe "#updated_bun_lock_content" do
    context "when the dependency is only declared outside the lockfile's root" do
      it "raises DependencyFileNotResolvable without running bun" do
        expect { updater.updated_bun_lock_content(bun_lock) }.to raise_error(
          Dependabot::DependencyFileNotResolvable,
          %r{etag is only declared in /packages/remote/package\.json}
        )
        expect(Dependabot::Bun::Helpers).not_to have_received(:run_bun_command)
      end
    end

    context "when the dependency is also declared in the job's package.json" do
      let(:root_package_json_content) { '{"name":"app","dependencies":{"etag":"^1.0.0"}}' }

      it "installs it there without targeting the outside manifest with --filter" do
        updater.updated_bun_lock_content(bun_lock)

        expect(Dependabot::Bun::Helpers).not_to have_received(:run_bun_command)
          .with(array_including("--filter"), any_args)
        expect(Dependabot::Bun::Helpers).to have_received(:run_bun_command)
          .with(["install", "etag@1.8.1", "--save-text-lockfile", "--ignore-scripts"], any_args)
      end
    end

    context "when the lockfile is in a parent directory that contains the manifest" do
      let(:bun_lock_name) { "../bun.lock" }

      it "targets the manifest's workspace with --filter" do
        updater.updated_bun_lock_content(bun_lock)

        expect(Dependabot::Bun::Helpers).to have_received(:run_bun_command).with(
          ["install", "etag@1.8.1", "--filter", "./../packages/remote", "--save-text-lockfile", "--ignore-scripts"],
          any_args
        )
      end
    end

    context "when bun reports that a filter matched no workspace" do
      let(:bun_lock_name) { "../bun.lock" }

      before do
        message = "error: No workspace packages matched the filter \"./../packages/remote\"\n"
        allow(Dependabot::Bun::Helpers).to receive(:run_bun_command).and_raise(
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: message, error_context: {})
        )
      end

      it "raises DependencyFileNotResolvable" do
        expect { updater.updated_bun_lock_content(bun_lock) }
          .to raise_error(Dependabot::DependencyFileNotResolvable, %r{matches "./../packages/remote"})
      end
    end

    context "when bun blocks a version published within the minimum release age" do
      let(:root_package_json_content) { '{"name":"app","dependencies":{"etag":"^1.0.0"}}' }
      let(:bun_lock_name) { "../bun.lock" }

      before do
        message = "error: Version \"pkg@1.0.0\" was published within minimum release age of 259200 seconds\n"
        allow(Dependabot::Bun::Helpers).to receive(:run_bun_command).and_raise(
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: message, error_context: {})
        )
      end

      it "raises DependencyFileNotResolvable" do
        expect { updater.updated_bun_lock_content(bun_lock) }
          .to raise_error(Dependabot::DependencyFileNotResolvable, /minimum release age/)
      end
    end
  end
end
