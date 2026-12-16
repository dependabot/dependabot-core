# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/npm_and_yarn/file_parser"

RSpec.describe Dependabot::NpmAndYarn::FileParser do
  it "keeps the Git ref out of the requirement and uses the JSR registry for jsr dependencies" do
    file = Dependabot::DependencyFile.new(
      name: "package.json",
      content: '{"dependencies":{"demo":"org/repo#main","other":"jsr:@scope/pkg@^1.0"}}'
    )
    dependencies = described_class.new(dependency_files: [file], source: nil).parse
    git = dependencies.fetch(0).requirements.fetch(0)

    expect(git.requirement_string).to be_nil
    expect(git.source_hash).to eq(type: "git", url: "https://github.com/org/repo", branch: nil, ref: "main")
    expect(dependencies.fetch(1).requirements.fetch(0).source_hash).to eq(type: "registry", url: "https://npm.jsr.io")
  end

  describe ".each_dependency" do
    it "identifies malformed sections without exposing their contents" do
      expect { described_class.each_dependency("dependencies" => 123) { |name| name } }
        .to raise_error(TypeError, "package.json: dependencies must be an object or array")
    end

    it "rejects a non-string dependency name before yielding it" do
      expect { described_class.each_dependency("devDependencies" => [{}]) { |name| name } }
        .to raise_error(TypeError, "package.json: devDependencies keys must be strings")
    end

    it "preserves raw array pairs and lone names" do
      entries = T.let([], T::Array[[String, Object]])
      described_class.each_dependency("dependencies" => [["first", false], "second"]) do |name, value, _type|
        entries << [name, value]
      end

      expect(entries).to eq([["first", false], ["second", nil]])
    end
  end
end
