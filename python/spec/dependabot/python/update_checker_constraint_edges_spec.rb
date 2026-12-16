# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/python/update_checker"
require "dependabot/python/file_updater"
require "dependabot/dependency_group"

ConstraintEdgeRequirementInput =
  T.type_alias do
    T::Hash[
      Symbol,
      T.any(
        String,
        T::Array[String],
        T.nilable(Dependabot::DependencyRequirement::Source)
      )
    ]
  end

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

  sig do
    params(
      ignored: T::Array[String],
      dependency_files: T::Array[Dependabot::DependencyFile],
      dependency: Dependabot::Dependency
    ).returns(Dependabot::UpdateCheckers::Base)
  end
  def constraint_checker(
    ignored: [],
    dependency_files: [file],
    dependency: T.must(
      pins.find do |pin|
        pin.name == "parent"
      end
    )
  )
    described_class.new(
      dependency: dependency,
      dependency_files: dependency_files,
      credentials: [],
      dependency_group: group,
      options: { pip_peer_ignores: ->(_peer) { ignored } }
    )
  end

  sig do
    params(name: String, version: String, requirements: T::Array[ConstraintEdgeRequirementInput])
      .returns(Dependabot::Dependency)
  end
  def dependency_with_requirements(name, version, requirements)
    Dependabot::Dependency.new(
      name: name,
      version: version,
      package_manager: "pip",
      requirements: requirements.map { |requirement| Dependabot::DependencyRequirement.create(requirement) }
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

  it "recursively loads included constraint files" do
    files = [
      Dependabot::DependencyFile.new(name: "requirements.txt", content: "-c constraints.txt\n"),
      Dependabot::DependencyFile.new(name: "constraints.txt", content: "-c nested/base.txt\nchild==1.0 # via parent\n"),
      Dependabot::DependencyFile.new(name: "nested/base.txt", content: "parent==1.0\n")
    ]
    dependency = dependency_with_requirements(
      "parent",
      "1.0",
      [{
        file: "requirements.txt", requirement: "==1.0", groups: [], source: nil
      }]
    )

    applicable = constraint_checker(dependency_files: files, dependency: dependency)
                 .send(:pip_version_resolver).send(:applicable_constraint_files)

    expect(applicable.map(&:name)).to contain_exactly("requirements.txt", "constraints.txt", "nested/base.txt")
  end

  it "loads all constraints declared by the matching pyproject" do
    files = [
      Dependabot::DependencyFile.new(
        name: "pyproject.toml",
        content: "[project]\nname = 'demo'\nversion = '1.0'\n[tool.pip]\nconstraints = ['parent.txt', 'child.txt']\n"
      ),
      Dependabot::DependencyFile.new(name: "parent.txt", content: "parent==1.0\n"),
      Dependabot::DependencyFile.new(name: "child.txt", content: "child==1.0 # via parent\n")
    ]
    dependency = dependency_with_requirements(
      "parent",
      "1.0",
      [{
        file: "parent.txt", requirement: "==1.0", groups: [], source: nil
      }]
    )

    applicable = constraint_checker(dependency_files: files, dependency: dependency)
                 .send(:pip_version_resolver).send(:applicable_constraint_files)

    expect(applicable.map(&:name)).to contain_exactly("parent.txt", "child.txt")
  end

  it "loads sibling constraints from the requirements manifest that includes the pin" do
    files = [
      Dependabot::DependencyFile.new(name: "requirements.txt", content: "-c parent.txt\n-c child.txt\n"),
      Dependabot::DependencyFile.new(name: "parent.txt", content: "parent==1.0\n"),
      Dependabot::DependencyFile.new(name: "child.txt", content: "child==1.0 # via parent\n")
    ]
    dependency = dependency_with_requirements(
      "child",
      "1.0",
      [{
        file: "child.txt", requirement: "==1.0", groups: [], source: nil
      }]
    )

    applicable = constraint_checker(dependency_files: files, dependency: dependency)
                 .send(:pip_version_resolver).send(:applicable_constraint_files)

    expect(applicable.map(&:name)).to contain_exactly("parent.txt", "child.txt")
  end

  it "preserves compatible non-exact manifest requirements when updating a constraint pin" do
    files = [
      Dependabot::DependencyFile.new(name: "pyproject.toml", content: "[tool.pip]\nconstraints = ['pins.txt']\n"),
      Dependabot::DependencyFile.new(name: "pins.txt", content: "parent==1.0\nchild==1.0 # via parent\n")
    ]
    dependency = dependency_with_requirements(
      "parent",
      "1.0",
      [
        { file: "pyproject.toml", requirement: ">=1.0", groups: [], source: nil },
        { file: "pins.txt", requirement: "==1.0", groups: [], source: nil }
      ]
    )
    resolver = constraint_checker(dependency_files: files, dependency: dependency).send(:pip_version_resolver)

    updated = resolver.send(:update_pin, dependency, "2.0")

    expect(updated&.requirements&.map(&:requirement_string)).to eq([">=1.0", "==2.0"])
    expect(resolver.send(:update_pin, dependency, "0.5")).to be_nil

    source_dependency = dependency_with_requirements(
      "parent",
      "1.0",
      [
        {
          file: "pyproject.toml", requirement: ">=1.0", groups: [],
          source: { type: "git", url: "https://example.com/parent.git" }
        },
        { file: "pins.txt", requirement: "==1.0", groups: [], source: nil }
      ]
    )
    expect(resolver.send(:update_pin, source_dependency, "2.0")).to be_nil

    unversioned_source_dependency = dependency_with_requirements(
      "parent",
      "1.0",
      [
        {
          file: "pyproject.toml", requirement: nil, groups: [],
          source: { type: "git", url: "https://example.com/parent.git", ref: "v1.0" }
        },
        { file: "pins.txt", requirement: "==1.0", groups: [], source: nil }
      ]
    )
    expect(resolver.send(:update_pin, unversioned_source_dependency, "2.0")).to be_nil
  end
end
