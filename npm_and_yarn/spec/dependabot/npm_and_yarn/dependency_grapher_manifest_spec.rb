# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/npm_and_yarn"
require "dependabot/npm_and_yarn/dependency_grapher"

RSpec.describe Dependabot::NpmAndYarn::DependencyGrapher do
  extend T::Sig

  sig { params(content: String).returns(Dependabot::NpmAndYarn::DependencyGrapher) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  def graph_for(content)
    manifest = Dependabot::DependencyFile.new(name: "package.json", content: content)
    parser = Dependabot::NpmAndYarn::FileParser.new(dependency_files: [manifest], source: nil, credentials: [])
    described_class.new(file_parser: parser)
  end

  it "uses packageManager ahead of engines when generating a temporary lockfile" do
    graph = graph_for(<<~JSON)
      {"packageManager":"npm@10.0.0","engines":{"yarn":"1.x","cordovaDependencies":{}},"dependencies":{"demo":"1.0.0"}}
    JSON
    lock = Dependabot::DependencyFile.new(name: "package-lock.json", content: '{"lockfileVersion":3,"packages":{}}')
    generator_class = Dependabot::NpmAndYarn::DependencyGrapher::LockfileGenerator
    generator = instance_double(generator_class, generate: lock)
    allow(generator_class).to receive(:new).and_return(generator)
    allow(Dependabot.logger).to receive(:warn)

    expect(graph.resolved_dependencies.keys).to include("pkg:npm/demo@1.0.0")
    expect(generator_class).to have_received(:new).with(hash_including(package_manager: "npm"))
    expect(Dependabot.logger).to have_received(:warn).with(/generated a temporary lockfile/)
  end

  it "reports invalid JSON before attempting lockfile generation" do
    generator_class = Dependabot::NpmAndYarn::DependencyGrapher::LockfileGenerator
    allow(generator_class).to receive(:new)

    expect { graph_for("{").prepare! }.to raise_error(Dependabot::DependencyFileNotParseable)
    expect(generator_class).not_to have_received(:new)
  end
end
