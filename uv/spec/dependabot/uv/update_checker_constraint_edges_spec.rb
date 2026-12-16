# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency_group"
require "dependabot/uv/file_updater"
require "dependabot/uv/update_checker"
require "sorbet-runtime"

RSpec.describe Dependabot::Uv::UpdateChecker do
  extend T::Sig

  sig { returns(T::Array[Dependabot::DependencyFile]) }
  def files
    [
      Dependabot::DependencyFile.new(name: "requirements.txt", content: "-c constraints.txt\nparent==1.0\n"),
      Dependabot::DependencyFile.new(name: "constraints.txt", content: "child==1.0\n    # via parent\n")
    ]
  end

  sig { params(dependency_files: T::Array[Dependabot::DependencyFile]).returns(Dependabot::Uv::UpdateChecker) }
  def constraint_checker(dependency_files)
    parent = pin("parent", "requirements.txt")
    group = Dependabot::DependencyGroup.new(name: "pair", rules: { "patterns" => ["*"] })
    group.dependencies.push(parent, pin("child", "constraints.txt"))

    described_class.new(
      dependency: parent,
      dependency_files: dependency_files,
      credentials: [],
      dependency_group: group,
      options: { pip_peer_ignores: ->(_peer) { [] }, pip_peer_advisories: ->(_peer) { [] } }
    )
  end

  sig { params(name: String, file: String).returns(Dependabot::Dependency) }
  def pin(name, file)
    requirement = Dependabot::DependencyRequirement.create(file: file, requirement: "==1.0", groups: [], source: nil)
    Dependabot::Dependency.new(
      name: name,
      version: "1.0",
      package_manager: "uv",
      requirements: [requirement]
    )
  end

  before do
    %w(parent child).each do |name|
      stub_request(:get, "https://pypi.org/simple/#{name}/")
        .to_return(body: %(<a href="https://files.example.org/#{name}-2.0.tar.gz">#{name}-2.0.tar.gz</a>))
    end
    allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess).and_call_original
    allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
      .with(hash_including(function: "resolve_constraint_edges")).and_return("child" => %w(1.0 2.0))
  end

  it "only updates a uv constraint pin together with its compatible companion" do
    dependency_files = files
    checker = constraint_checker(dependency_files)
    expect(checker.can_update?(requirements_to_unlock: :own)).to be(false)

    updates = checker.updated_dependencies(requirements_to_unlock: :all)
    expect(updates.map(&:name)).to eq(%w(parent child))

    updated = Dependabot::Uv::FileUpdater.new(dependencies: updates, dependency_files: dependency_files, credentials: [])
                                         .updated_dependency_files
    expect(updated.to_h { |file| [file.name, file.content] }).to eq(
      "requirements.txt" => "-c constraints.txt\nparent==2.0\n",
      "constraints.txt" => "child==2.0\n    # via parent\n"
    )
  end
end
