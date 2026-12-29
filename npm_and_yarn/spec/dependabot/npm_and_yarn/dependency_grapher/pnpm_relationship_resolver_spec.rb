# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/npm_and_yarn/dependency_grapher"
require "dependabot/npm_and_yarn/dependency_grapher/pnpm_relationship_resolver"

RSpec.describe Dependabot::NpmAndYarn::DependencyGrapher::PnpmRelationshipResolver do
  extend T::Sig

  sig { returns(T::Hash[String, T::Array[String]]) }
  subject(:relationships) { described_class.new(lockfile).relationships }

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(Dependabot::DependencyFile) }
  let(:lockfile) { Dependabot::DependencyFile.new(name: "pnpm-lock.yaml", content: content) }

  sig { returns(String) }
  let(:content) do
    <<~YAML
      lockfileVersion: '9.0'
      snapshots:
        esbuild@0.28.2:
          optionalDependencies:
            '@esbuild/darwin-arm64': 0.28.2
            '@esbuild/linux-x64': 0.28.2
            '@esbuild/missing-platform': 0.28.2
        parent@1.0.0(react@18.2.0):
          dependencies:
            child: 2.0.0(react@18.2.0)
          optionalDependencies:
            opt-child: 3.1.0(react@18.2.0)
            aliased-opt: real-opt@4.0.0
            absent-opt: 9.9.9
        '@esbuild/darwin-arm64@0.28.2': {}
        '@esbuild/linux-x64@0.28.2': {}
        child@2.0.0(react@18.2.0): {}
        opt-child@3.1.0(react@18.2.0): {}
        real-opt@4.0.0: {}
    YAML
  end
  # rubocop:enable RSpec/ScatteredLet

  it "resolves present optionalDependencies, skips absent targets, and strips peer metadata" do
    expect(relationships).to eq(
      "esbuild@0.28.2" => %w(@esbuild/darwin-arm64@0.28.2 @esbuild/linux-x64@0.28.2),
      "parent@1.0.0" => %w(child@2.0.0 opt-child@3.1.0 real-opt@4.0.0)
    )
  end

  context "with a v6 lockfile using /name@version keys" do
    sig { returns(String) }
    let(:content) do
      <<~YAML
        lockfileVersion: '6.0'
        packages:
          /parent@1.0.0:
            optionalDependencies:
              present-opt: 2.0.0(react@18.2.0)
              absent-opt: 3.0.0
          /present-opt@2.0.0(react@18.2.0): {}
      YAML
    end

    it "matches leading-slash keys and skips absent optional targets" do
      expect(relationships).to eq("parent@1.0.0" => %w(present-opt@2.0.0))
    end
  end
end
