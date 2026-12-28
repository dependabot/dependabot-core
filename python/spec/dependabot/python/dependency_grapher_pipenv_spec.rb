# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/python"
require "dependabot/python/dependency_grapher"

RSpec.describe Dependabot::Python::DependencyGrapher do
  extend T::Sig

  sig { returns(Dependabot::Python::DependencyGrapher) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:pipenv_graph) do
    files = [
      Dependabot::DependencyFile.new(
        name: "Pipfile",
        content: fixture("pyproject_files", "pipenv_dependency_grapher.toml")
      ),
      Dependabot::DependencyFile.new(
        name: "Pipfile.lock",
        content: fixture("dependency_grapher", "pipfile_lock_with_dependencies.json")
      )
    ]
    parser = Dependabot::Python::FileParser.new(dependency_files: files, source: nil, credentials: [])
    described_class.new(file_parser: parser)
  end

  it "keeps valid children from the last matching parent and filters out unlocked packages" do
    output = <<~JSON
      [
        null, {"package":{"package_name":42}},
        {"package":{"package_name":"requests"},"dependencies":[{"package_name":"idna"}]},
        {"package":{"package_name":"Requests[test]"},"dependencies":[
          false, {"package_name":null}, {"package_name":"charset_Normalizer"},
          {"package_name":"unknown"}, {"package_name":"certifi"}, {"package_name":"certifi"}
        ]},
        {"package":{"package_name":"certifi"},"dependencies":42}
      ]
    JSON
    runner = instance_double(Dependabot::Python::PipenvRunner, run_pipenv_graph: output)
    allow(Dependabot::Python::PipenvRunner).to receive(:new).and_return(runner)

    resolved = pipenv_graph.resolved_dependencies
    expect(resolved.fetch("pkg:pypi/requests@2.32.5").dependencies)
      .to eq(%w(pkg:pypi/charset-normalizer@3.3.2 pkg:pypi/certifi@2024.2.2 pkg:pypi/certifi@2024.2.2))
    expect(resolved.fetch("pkg:pypi/certifi@2024.2.2").dependencies).to be_empty
    expect(pipenv_graph.errored_fetching_subdependencies).to be(false)
    expect(runner).to have_received(:run_pipenv_graph).once
  end

  it "warns about a non-array response without marking the command as failed" do
    runner = instance_double(Dependabot::Python::PipenvRunner, run_pipenv_graph: "{}")
    allow(Dependabot::Python::PipenvRunner).to receive(:new).and_return(runner)
    allow(Dependabot.logger).to receive(:warn)

    expect(pipenv_graph.resolved_dependencies.values.map(&:dependencies)).to all(be_empty)
    expect(pipenv_graph.errored_fetching_subdependencies).to be(false)
    expect(Dependabot.logger).to have_received(:warn).with(/expected a JSON array/).once
  end
end
