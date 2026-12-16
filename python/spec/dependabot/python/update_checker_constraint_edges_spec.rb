# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/python/update_checker"
require "dependabot/python/file_updater"
require "dependabot/dependency_group"

RSpec.describe Dependabot::Python::UpdateChecker do
  extend T::Sig

  sig { returns(Dependabot::DependencyFile) }
  def file
    Dependabot::DependencyFile.new(name: "constraints.txt", content: "parent==1.0\nchild==1.0\n    # via parent\n")
  end

  sig { returns(T::Array[Dependabot::Dependency]) }
  def pins
    project = Dependabot::DependencyFile.new(
      name: "pyproject.toml",
      content: "[project]\nname = 'demo'\nversion = '1.0'\ndependencies = ['parent']\n"
    )
    Dependabot::Python::FileParser.new(dependency_files: [project, file], source: nil).parse
  end

  sig { returns(Dependabot::DependencyGroup) }
  def group
    Dependabot::DependencyGroup.new(name: "pair", rules: { "patterns" => ["*"] }).tap do |pair|
      pair.dependencies.concat(pins)
    end
  end

  sig { params(ignored: T::Array[String]).returns(Dependabot::UpdateCheckers::Base) }
  def constraint_checker(ignored: [])
    described_class.new(
      dependency: T.must(pins.find { |pin| pin.name == "parent" }),
      dependency_files: [file],
      credentials: [],
      dependency_group: group,
      options: { pip_peer_ignores: ->(_peer) { ignored } }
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

  it "only writes the update as a pair" do
    checker = constraint_checker
    expect(checker.can_update?(requirements_to_unlock: :own)).to be(false)
    updates = checker.updated_dependencies(requirements_to_unlock: :all)
    expect(updates.map(&:name)).to eq(%w(parent child))
    updater = Dependabot::Python::FileUpdater.new(dependencies: updates, dependency_files: [file], credentials: [])
    expect(updater.updated_dependency_files.first&.content).to eq("parent==2.0\nchild==2.0\n    # via parent\n")
  end

  it "does not unlock the pair when the companion release is ignored" do
    expect(constraint_checker(ignored: ["==2.0"]).can_update?(requirements_to_unlock: :all)).to be(false)
  end
end
