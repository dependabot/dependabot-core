# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/npm_and_yarn/file_updater/yarn_lockfile_updater"

RSpec.describe Dependabot::NpmAndYarn::FileUpdater::YarnLockfileUpdater do
  extend T::Sig

  sig { params(lock: Dependabot::DependencyFile).returns(String) }
  def update_lock(lock)
    file = File.join(File.dirname(lock.name), "package.json").delete_prefix("./")
    manifest = Dependabot::DependencyFile.new(name: file, content: '{"dependencies":{"demo":"^1.0.0"}}')
    previous = { file: file, requirement: "^1.0.0", groups: ["dependencies"], source: nil }
    dependency = Dependabot::Dependency.new(
      name: "demo",
      version: "2.0.0",
      previous_version: "1.0.0",
      package_manager: "npm_and_yarn",
      requirements: [previous.merge(requirement: "^2.0.0")],
      previous_requirements: [previous]
    )
    described_class.new(
      dependencies: [dependency], dependency_files: [manifest, lock], repo_contents_path: nil, credentials: []
    ).updated_yarn_lock_content(lock)
  end

  it "sends workspace-relative requirements to Yarn Classic" do
    lock = Dependabot::DependencyFile.new(name: "app/yarn.lock", content: "# yarn lockfile v1\n")
    allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess).and_return({ "yarn.lock" => "updated" })

    expect(update_lock(lock)).to eq("updated")
    expect(Dependabot::SharedHelpers).to have_received(:run_helper_subprocess) do |**kwargs|
      expect(kwargs.fetch(:function)).to eq("yarn:update")
      expect(JSON.parse(kwargs.fetch(:args).last.to_json)).to eq(
        [{
          "name" => "demo", "version" => "2.0.0",
          "requirements" => [
            { "file" => "package.json", "requirement" => "^2.0.0", "groups" => ["dependencies"], "source" => nil }
          ]
        }]
      )
    end
  end

  it "checks the previous version and requirement when the Classic update cannot resolve" do
    lock = Dependabot::DependencyFile.new(name: "app/yarn.lock", content: "# yarn lockfile v1\n")
    error = Dependabot::SharedHelpers::HelperSubprocessFailed.new(
      message: "Couldn't find any versions for \"demo\" that matches \"^2.0.0\"",
      error_context: { function: "yarn:update" }
    )
    attempts = T.let([], T::Array[String])
    allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess) do |**kwargs|
      attempts << kwargs.fetch(:args).last.to_json
      raise error if attempts.size == 1

      { "yarn.lock" => "original" }
    end

    expect { update_lock(lock) }.to raise_error(Dependabot::InconsistentRegistryResponse)
    previous = JSON.parse(attempts.fetch(1)).first
    expect(previous.fetch("version")).to eq("1.0.0")
    expect(previous.fetch("requirements").first).to include("file" => "package.json", "requirement" => "^1.0.0")
  end

  it "does not pin a target already resolved by Berry" do
    content = "__metadata:\n  version: 8\n\"demo@npm:^2.0.0\":\n  version: 2.0.0\n"
    lock = Dependabot::DependencyFile.new(name: "yarn.lock", content: content)
    allow(Dependabot::NpmAndYarn::Helpers).to receive(:yarn_berry_args).and_return("")
    allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_yarn_command).with("install", env: nil).and_return("")

    expect(update_lock(lock)).to eq(content)
    expect(Dependabot::NpmAndYarn::Helpers).to have_received(:run_yarn_command).once
  end

  it "restores the manifest and range before reinstalling a different Berry resolution" do
    content = "__metadata:\n  version: 8\n\"demo@npm:^2.0.0\":\n  version: 2.1.0\n"
    lock = Dependabot::DependencyFile.new(name: "yarn.lock", content: content)
    commands = T.let([], T::Array[String])
    allow(Dependabot::NpmAndYarn::Helpers).to receive(:yarn_berry_args).and_return("")
    allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_yarn_command) do |command, **_kwargs|
      commands << command
      if command == "up demo@2.0.0"
        File.write("package.json", '{"dependencies":{"demo":"2.0.0"}}')
        File.write("yarn.lock", content.sub("^2.0.0", "2.0.0").sub("2.1.0", "2.0.0"))
      else
        expect(File.read("package.json")).to eq('{"dependencies":{"demo":"^2.0.0"}}')
      end
      ""
    end

    expect(update_lock(lock)).to eq(content.sub("2.1.0", "2.0.0"))
    expect(commands).to eq(["install", "up demo@2.0.0", "install"])
  end
end
