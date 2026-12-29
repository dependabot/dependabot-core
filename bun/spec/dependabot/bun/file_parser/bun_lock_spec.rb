# typed: false
# frozen_string_literal: true

# Sorbet resolves instance fixtures and matchers in loop-generated malformed-payload examples as class methods.

require "spec_helper"
require "dependabot/bun/file_parser/bun_lock"

RSpec.describe Dependabot::Bun::FileParser::BunLock do
  subject(:reader) { described_class.new(file) }

  let(:file) { Dependabot::DependencyFile.new(name: "bun.lock", content: data.to_json) }
  let(:entry) { ["example@1.2.0", "https://registry.example", { "dependencies" => { "child" => "^1" } }, "integrity"] }
  let(:data) { { "lockfileVersion" => 0, "packages" => { "example" => entry } } }

  it "exposes typed package records" do
    record = reader.records.fetch("example")
    expect(record).to have_attributes(name: "example", version: "1.2.0", dependency_names: ["child"])
  end

  it "does not reinterpret the registry field as a resolved URL" do
    expect(reader.details("example", "^9", "package.json"))
      .to have_attributes(version: "1.2.0", resolved: nil, resolution: nil)
  end

  it "returns no details for a missing package key" do
    expect(reader.details("missing", nil, "package.json")).to be_nil
  end

  context "with a nested package key" do
    let(:data) { { "lockfileVersion" => 1, "packages" => { "parent/example" => entry } } }

    it "keeps lookup keys separate from names" do
      expect(reader.details("example", nil, "package.json")).to be_nil
      expect(reader.details("parent/example", nil, "package.json").version).to eq("1.2.0")
      expect(reader.dependencies.dependencies.first.name).to eq("example")
    end
  end

  context "with a non-registry tuple" do
    let(:entry) { ["example@file:../local", { "dependencies" => { "hidden" => "1" } }] }

    it "preserves the resolution without inventing a version or URL" do
      expect(reader.details("example", nil, "package.json"))
        .to have_attributes(version: nil, resolved: nil, resolution: "file:../local")
    end

    it "reads its dependencies from the first field without listing the package itself" do
      expect(reader.records.fetch("example").dependency_names).to eq(["hidden"])
      expect(reader.dependencies.dependencies).to be_empty
    end
  end

  context "with a Git tuple" do
    let(:entry) { ["example@github:owner/repo#abc12", { "dependencies" => { "child" => "1" } }, "owner-repo-abc12"] }

    it "doesn't mistake its tag for the package details" do
      expect(reader.records.fetch("example")).to have_attributes(version: nil, dependency_names: ["child"])
    end
  end

  context "with an optional dependency" do
    let(:entry) { ["example@1.2.0", "", { "dependencies" => { "a" => "" }, "optionalDependencies" => { "b" => "" } }] }

    it "includes it in the dependency names" do
      expect(reader.records.fetch("example").dependency_names).to eq(%w(a b))
    end
  end

  context "with a Git SSH resolution" do
    let(:entry) { ["example@git+ssh://git@example.com/org/repo.git#main", "", {}] }

    it "keeps the user and host in the resolution" do
      expect(reader.details("example", nil, "package.json"))
        .to have_attributes(version: nil, resolution: "git+ssh://git@example.com/org/repo.git#main")
    end
  end

  context "with unused tuple fields" do
    let(:entry) { ["example@1.2.0", [], "unconsumed", false] }

    it "does not decode them for dependency or version lookup" do
      expect(reader.dependencies.dependencies.first.version).to eq("1.2.0")
      expect(reader.details("example", nil, "package.json").version).to eq("1.2.0")
    end

    it "reports malformed details only when graph data is requested" do
      expect { reader.records.fetch("example").dependency_names }
        .to raise_error(Dependabot::DependencyFileNotParseable, /packages.*example.*details must be an object/)
    end
  end

  context "with unconsumed dependency requirement values" do
    let(:entry) { ["example@1.2.0", "", { "dependencies" => { "child" => [], "second" => nil } }] }

    it "preserves child names without parsing unused ranges" do
      expect(reader.records.fetch("example").dependency_names).to eq(%w(child second))
    end
  end

  [nil, "invalid", [1], []].each do |value|
    context "with #{value.inspect} as a package tuple" do
      let(:entry) { value }

      it "reports malformed data for dependency parsing" do
        expect { reader.dependencies }.to raise_error(Dependabot::DependencyFileNotParseable)
      end

      it "preserves the graph's structural filter" do
        expect(reader.records.fetch("example").graph_compatible?).to be(false)
      end
    end
  end

  context "with a package that has the same name as a scoped one" do
    let(:data) do
      packages = {
        "child" => ["child@1.0.0", "", {}],
        "@scope/child" => ["@scope/child@2.0.0", "", {}],
        "@scope/parent" => ["@scope/parent@1.0.0", "", { "dependencies" => { "child" => "^1" } }]
      }
      { "lockfileVersion" => 1, "packages" => packages }
    end

    it "resolves the unscoped package for a scoped parent" do
      expect(described_class.consumer_versions(reader.records, "child")).to eq(["@scope/parent", "child"] => "1.0.0")
      expect(described_class.consumer_versions(reader.records, "@scope/child")).to be_empty
    end
  end

  context "with development dependencies" do
    let(:data) do
      packages = {
        "app" => ["app@workspace:apps/web"],
        "lib" => ["lib@workspace:packages/lib"],
        "test-tool" => ["test-tool@1.0.0", "", { "dependencies" => { "only-dev" => "1", "shared" => "1" } }],
        "runtime" => ["runtime@1.0.0", "", { "dependencies" => { "shared" => "1" } }],
        "only-dev" => ["only-dev@1.0.0", "", {}],
        "shared" => ["shared@1.0.0", "", {}],
        "lib-tool" => ["lib-tool@1.0.0", "", {}],
        "root-only" => ["root-only@1.0.0", "", {}]
      }
      workspaces = {
        "" => { "name" => "root", "dependencies" => { "root-only" => "1" } },
        "apps/web" => {
          "name" => "app", "dependencies" => { "lib" => "workspace:*" }, "devDependencies" => { "test-tool" => "1" }
        },
        "packages/lib" => {
          "name" => "lib", "dependencies" => { "runtime" => "1" }, "devDependencies" => { "lib-tool" => "1" }
        }
      }
      { "lockfileVersion" => 1, "workspaces" => workspaces, "packages" => packages }
    end

    it "marks the packages that only they need" do
      production, development = reader.dependencies.dependencies.partition(&:production?)
      expect(production.map(&:name)).to contain_exactly("runtime", "shared", "root-only")
      expect(development.map(&:name)).to contain_exactly("test-tool", "only-dev", "lib-tool")
    end

    context "when the job targets a workspace member" do
      let(:file) do
        Dependabot::DependencyFile.new(name: "../../bun.lock", content: data.to_json, directory: "/apps/web")
      end

      it "lists the packages that the member needs, including through another workspace" do
        production, development = reader.dependencies.dependencies.partition(&:production?)
        expect(production.map(&:name)).to contain_exactly("runtime", "shared")
        expect(development.map(&:name)).to contain_exactly("test-tool", "only-dev")
      end
    end
  end

  context "with a Git dependency in an ancestor lockfile" do
    let(:entry) { ["example@github:owner/repo#abc1234", {}, "owner-repo-abc1234"] }
    let(:data) do
      workspaces = { "app" => { "name" => "app", "dependencies" => { "example" => "github:owner/repo" } } }
      { "lockfileVersion" => 1, "workspaces" => workspaces, "packages" => { "example" => entry } }
    end
    let(:file) { Dependabot::DependencyFile.new(name: "../bun.lock", content: data.to_json, directory: "/app") }

    it "leaves the dependency to the member's manifest" do
      expect(reader.records).to have_key("example")
      expect(reader.details("example", nil, "package.json")).to be_nil
    end
  end

  context "with no packages map" do
    let(:data) { { "lockfileVersion" => 0 } }

    it "preserves the optional graph and lookup view" do
      expect(reader.records).to be_nil
      expect(reader.details("example", nil, "package.json")).to be_nil
    end

    it "still rejects the missing map for dependency enumeration" do
      expect { reader.dependencies }.to raise_error(Dependabot::DependencyFileNotParseable, /packages/)
    end
  end

  it "leaves file content unchanged" do
    original = file.content.dup
    reader.dependencies
    reader.details("example", nil, "package.json")
    expect(file.content).to eq(original)
  end

  describe ".consumer_path" do
    let(:data) do
      {
        "lockfileVersion" => 1,
        "packages" => {
          "@scope/parent" => ["@scope/parent@1.1.0", "", { "dependencies" => { "@scope/middle" => "^1.0.0" } }, ""],
          "@scope/middle" => ["@scope/middle@1.1.0", "", { "dependencies" => { "child" => "^1.0.0" } }, ""],
          "child" => ["child@1.0.1", "", {}, ""]
        }
      }
    end

    it "follows scoped packages to the copy that Bun hoisted" do
      path = "@scope/parent/@scope/middle/child"

      expect(described_class.consumer_path(reader.records, path)).to eq("child")
    end

    it "is nil if the parent no longer needs the package" do
      expect(described_class.consumer_path(reader.records, "@scope/parent/child")).to be_nil
    end
  end

  describe "#overridden_names" do
    let(:data) do
      {
        "lockfileVersion" => 3,
        "overrides" => {
          "plain" => "1.0.0", "@scope/ranged@^1.0.0" => { "." => "1.0.1", "@scope/child@2" => { "." => "2.0.1" } }
        }
      }
    end

    it "includes scoped, ranged and nested entries" do
      expect(reader.overridden_names).to include("plain", "@scope/ranged", "@scope/child")
    end
  end

  describe "#independent?" do
    let(:data) do
      {
        "lockfileVersion" => 1,
        "workspaces" => {
          "" => { "name" => "root", "dependencies" => { "tagged" => "latest", "example" => "^1.0.0" } },
          "apps/api" => { "name" => "api", "dependencies" => { "child" => "^1.0.0" } },
          "apps/web" => { "name" => "web", "dependencies" => { "tagged" => "release-1.x", "other" => "^1.0.0" } }
        },
        "overrides" => { "pinned" => "1.0.0" },
        "packages" => %w(tagged example child other pinned).to_h { |name| [name, ["#{name}@1.0.0", "", {}, ""]] }
      }
    end

    it "is false only if an override or a dist-tag of the same workspace member can change the version" do
      expect(%w(example child other pinned missing).to_h { |name| [name, reader.independent?(name)] })
        .to eq("example" => true, "child" => true, "other" => false, "pinned" => false, "missing" => true)
    end
  end
end
