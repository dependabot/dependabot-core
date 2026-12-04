# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/npm_and_yarn/dependency_grapher"
require "dependabot/npm_and_yarn/dependency_grapher/pnpm_relationship_resolver"

RSpec.describe Dependabot::NpmAndYarn::DependencyGrapher::PnpmRelationshipResolver do
  subject(:relationships) { described_class.new(lockfile).relationships }

  let(:lockfile) do
    Dependabot::DependencyFile.new(
      name: "pnpm-lock.yaml",
      content: <<~YAML
        lockfileVersion: "13.0"
        packages:
          "parent@1.0.0":
            dependencies:
              child:
                specifier: "^2.0.0"
                version: "2.0.0"
          "child@2.0.0": {}
      YAML
    )
  end

  it "extracts the resolved version from v13 object references" do
    expect(relationships).to eq("parent@1.0.0" => ["child@2.0.0"])
  end
end
