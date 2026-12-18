# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/bun/file_parser"
require "dependabot/bun/file_updater/package_json_preparer"

RSpec.describe Dependabot::Bun::FileParser do
  it "distinguishes Git refs from semver constraints and leaves JSR sources unset" do
    file = Dependabot::DependencyFile.new(
      name: "package.json",
      content: <<~JSON
        {"dependencies":{"demo":"org/repo#main","lib":"gitlab:org/lib#^2.0","other":"jsr:@scope/pkg@^1.0"}}
      JSON
    )
    fetcher = instance_double(Dependabot::GitMetadataFetcher, tags: [])
    allow(Dependabot::GitMetadataFetcher).to receive(:new)
      .with(url: "https://gitlab.com/org/lib", credentials: []).and_return(fetcher)

    dependencies = described_class.new(dependency_files: [file], source: nil).parse
    git = dependencies.fetch(0).requirements.fetch(0)
    semver = dependencies.fetch(1).requirements.fetch(0)

    expect(git.requirement_string).to be_nil
    expect(git.source_hash).to eq(type: "git", url: "https://github.com/org/repo", branch: nil, ref: "main")
    expect(semver.requirement_string).to eq("^2.0")
    expect(fetcher).to have_received(:tags).once
    expect(semver.source_hash).to eq(type: "git", url: "https://gitlab.com/org/lib", branch: nil, ref: nil)
    expect(dependencies.fetch(2).requirements.fetch(0).source_hash).to be_nil
  end

  it "reports an invalid raw dependency section" do
    expect { described_class.each_dependency("optionalDependencies" => "bad") { |name| name } }
      .to raise_error(TypeError, "package.json: optionalDependencies must be an object or array")
  end

  it "lets the package preparer skip non-string values when finding SSH requirements" do
    preparer = Dependabot::Bun::FileUpdater::PackageJsonPreparer.new(
      package_json_content: '{"dependencies":{"raw":{},"missing":null,"lib":"git+ssh://git@example.com/org/lib#main"}}'
    )

    expect(preparer.swapped_ssh_requirements).to eq(["git+ssh://git@example.com/org/lib"])
  end
end
