# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/julia/file_updater"

RSpec.describe Dependabot::Julia::FileUpdater do
  extend T::Sig

  sig { params(files: T::Array[Dependabot::DependencyFile]).returns(T::Array[Dependabot::DependencyFile]) }
  def update(files)
    dependency = Dependabot::Dependency.new(
      name: "Example",
      version: "0.5.5",
      package_manager: "julia",
      requirements: [{ requirement: "0.5", file: "Project.toml", groups: ["deps"], source: nil }],
      metadata: { julia_uuid: "7876af07-990d-54b4-ab0e-23690620f79a" }
    )
    described_class.new(
      dependencies: [dependency],
      dependency_files: files,
      credentials: [],
      options: { registries: { julia: [false] } }
    ).updated_dependency_files
  end

  sig { returns(Dependabot::DependencyFile) }
  let(:project) { Dependabot::DependencyFile.new(name: "Project.toml", content: "[compat]\nExample = \"0.4\"\n") }

  it "reports malformed registry options before resolving a manifest" do
    manifest = Dependabot::DependencyFile.new(name: "Manifest.toml", content: "")

    expect { update([project, manifest]) }.to raise_error(TypeError, "registries.julia[0] must be a hash")
  end

  it "updates project files without reading unused registry options" do
    expect(update([project]).map(&:content)).to eq(["[compat]\nExample = \"0.5\"\n"])
  end
end
