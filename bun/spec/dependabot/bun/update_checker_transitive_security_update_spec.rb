# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/bun"
require "support/bun_security_update_project"

RSpec.describe Dependabot::Bun::UpdateChecker do
  extend T::Sig

  sig { returns(BunSecurityUpdateProject) }
  let(:project) { BunSecurityUpdateProject.new }

  around { |example| BunSecurityUpdateProject.with_cache { example.run } }

  after { project.close }

  it "updates a plain subdependency in the lockfile without adding a direct dependency" do
    project.initial_child_version = "1.0.0"
    project.releases.fetch("test-parent")["1.0.0"] = { "test-child" => "^1.0.0" }
    update = Dependabot::Dependency.new(
      name: "test-child", package_manager: "bun", previous_version: "1.0.0", version: "1.0.1", requirements: []
    )

    files = Dependabot::Bun::FileUpdater.new(
      dependency_files: project.files,
      credentials: [],
      repo_contents_path: write_tmp_repo(project.files, tmp_dir_path: ENV.fetch("BUN_INSTALL_CACHE_DIR")),
      dependencies: [update]
    ).updated_dependency_files

    expect(files.map(&:name)).to eq(["bun.lock"])
    lock = YAML.safe_load(T.must(files.fetch(0).content))
    expect(lock.dig("workspaces", "", "dependencies")).to eq("test-parent" => "1.0.0")
    expect(lock.fetch("packages").transform_values(&:first)).to eq(
      "test-parent" => "test-parent@1.0.0", "test-child" => "test-child@1.0.1"
    )
  end
end
