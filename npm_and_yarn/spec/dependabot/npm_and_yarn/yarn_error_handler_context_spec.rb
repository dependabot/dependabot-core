# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/npm_and_yarn/file_updater/yarn_lockfile_updater"

RSpec.describe Dependabot::NpmAndYarn::YarnErrorHandler do
  it "reports the handler's dependencies and the caller's lockfile for a missing local path" do
    dependencies = %w(first @org/second).map do |name|
      Dependabot::Dependency.new(name: name, version: "1.0.0", requirements: [], package_manager: "npm_and_yarn")
    end
    lock = Dependabot::DependencyFile.new(name: "yarn.lock", directory: "/app", content: "")
    handler = described_class.new(dependencies: dependencies, dependency_files: [lock])
    error = Dependabot::SharedHelpers::HelperSubprocessFailed.new(
      message: "\e[31mdemo refers to a non-existing file\e[0m",
      error_context: { function: "yarn:update" }
    )

    expect { handler.handle_error(error, { yarn_lock: lock }) }.to raise_error(
      Dependabot::DependencyFileNotResolvable,
      "Error whilst updating first, @org/second in /app/yarn.lock:\ndemo refers to a non-existing file"
    )
  end
end
