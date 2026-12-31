# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/bun/file_parser/bun_lock"
require "dependabot/bun/file_parser/bun_lock/dependency_type_resolver"

RSpec.describe Dependabot::Bun::FileParser::BunLock::DependencyTypeResolver do
  extend T::Sig

  sig { params(content: String).returns(T::Hash[String, T::Boolean]) }
  def production_by_key(content)
    file = Dependabot::DependencyFile.new(name: "bun.lock", content: content)
    lockfile = Dependabot::Bun::FileParser::BunLock.new(file)
    described_class.new(workspaces: lockfile.workspaces, records: T.must(lockfile.records)).production_by_key
  end

  context "with production and development chains" do
    sig { returns(String) }
    let(:content) { fixture("projects", "bun", "simple_v1", "bun.lock") }

    it "marks packages reached only through devDependencies as development" do
      expect(production_by_key(content)).to include(
        "@types/bun" => false,
        "bun-types" => false,
        "@types/node" => false,
        "@types/ws" => false,
        "undici-types" => false,
        "etag" => false
      )
    end

    it "marks packages reached through dependencies or peerDependencies as production" do
      expect(production_by_key(content)).to include(
        "fetch-factory" => true,
        "isomorphic-fetch" => true,
        "whatwg-fetch" => true,
        "node-fetch" => true,
        "encoding" => true,
        "iconv-lite" => true,
        "safer-buffer" => true,
        "is-stream" => true,
        "es6-promise" => true,
        "lodash" => true,
        "typescript" => true
      )
    end
  end

  context "with workspaces and nested copies" do
    sig { returns(String) }
    let(:content) { fixture("projects", "bun", "workspace_dependency_types", "bun.lock") }

    it "resolves copies nested under packages and under workspace names" do
      expect(production_by_key(content)).to eq(
        "debug" => true,
        "debug/ms" => true,
        "app/ms" => true,
        "tool/is-number" => true,
        "ms" => false,
        "is-number" => false
      )
    end
  end

  context "with copies nested under a transitive package" do
    sig { returns(String) }
    let(:content) { fixture("projects", "bun", "wildcard", "bun.lock") }

    it "prefers the nested copy over the hoisted one" do
      expect(production_by_key(content)).to include(
        "nock/lodash" => true,
        "deep-eql/type-detect" => true,
        "type-detect" => true,
        "@types/bun" => false
      )
    end
  end

  context "with a synthetic lockfile" do
    sig { params(root: T::Hash[String, Object], packages: T::Hash[String, Object]).returns(String) }
    def lockfile_content(root, packages)
      { "lockfileVersion" => 1, "workspaces" => { "" => root }, "packages" => packages }.to_json
    end

    sig { params(name: String, dependencies: T::Hash[String, String]).returns(T::Array[Object]) }
    def entry(name, dependencies = {})
      ["#{name}@1.0.0", "", { "dependencies" => dependencies }]
    end

    context "when a package is on both a production and a development path" do
      sig { returns(String) }
      let(:content) do
        root = { "dependencies" => { "app" => "*" }, "devDependencies" => { "tool" => "*" } }
        packages = {
          "app" => entry("app", "shared" => "*"),
          "tool" => entry("tool", "shared" => "*"),
          "shared" => entry("shared")
        }

        lockfile_content(root, packages)
      end

      it "keeps it production" do
        expect(production_by_key(content)).to eq("app" => true, "shared" => true, "tool" => false)
      end
    end

    context "when a production package lists a development package as an optional peer" do
      sig { returns(String) }
      let(:content) do
        root = { "dependencies" => { "app" => "*" }, "devDependencies" => { "typescript" => "*" } }
        packages = {
          "app" => [
            "app@1.0.0",
            "",
            { "peerDependencies" => { "typescript" => "*" }, "optionalPeers" => ["typescript"] }
          ],
          "typescript" => entry("typescript")
        }

        lockfile_content(root, packages)
      end

      it "keeps the optional peer development" do
        # Bun does not install an optional peer, so the production path does not reach it.
        expect(production_by_key(content)).to eq("app" => true, "typescript" => false)
      end
    end

    context "when a production package lists a peer it also depends on" do
      sig { returns(String) }
      let(:content) do
        root = { "dependencies" => { "app" => "*" }, "devDependencies" => { "typescript" => "*" } }
        packages = {
          "app" => [
            "app@1.0.0",
            "",
            {
              "dependencies" => { "typescript" => "*" },
              "peerDependencies" => { "typescript" => "*" },
              "optionalPeers" => ["typescript"]
            }
          ],
          "typescript" => entry("typescript")
        }

        lockfile_content(root, packages)
      end

      it "keeps the dependency edge" do
        expect(production_by_key(content)).to eq("app" => true, "typescript" => true)
      end
    end

    context "when packages depend on each other" do
      sig { returns(String) }
      let(:content) do
        root = { "devDependencies" => { "a" => "*" } }
        packages = { "a" => entry("a", "b" => "*"), "b" => entry("b", "a" => "*") }

        lockfile_content(root, packages)
      end

      it "visits each package once" do
        expect(production_by_key(content)).to eq("a" => false, "b" => false)
      end
    end

    context "when a copy is nested under a scoped package" do
      sig { returns(String) }
      let(:content) do
        root = { "devDependencies" => { "@scope/parent" => "*" } }
        packages = {
          "@scope/parent" => entry("@scope/parent", "child" => "*"),
          "@scope/parent/child" => entry("child"),
          "child" => entry("child")
        }

        lockfile_content(root, packages)
      end

      it "treats the scoped name as one level" do
        expect(production_by_key(content)).to eq("@scope/parent" => false, "@scope/parent/child" => false)
      end
    end

    context "when the closest nested copy is further up the tree" do
      sig { returns(String) }
      let(:content) do
        root = { "dependencies" => { "a" => "*" } }
        packages = {
          "a" => entry("a", "b" => "*"),
          "a/b" => entry("b", "c" => "*"),
          "a/c" => entry("c"),
          "c" => entry("c")
        }

        lockfile_content(root, packages)
      end

      it "moves up one level at a time" do
        expect(production_by_key(content)).to eq("a" => true, "a/b" => true, "a/c" => true)
      end
    end

    context "when a dependency is missing from packages" do
      sig { returns(String) }
      let(:content) do
        root = { "dependencies" => { "a" => "*" } }
        packages = { "a" => entry("a", "optional-peer" => "*"), "orphan" => entry("orphan") }

        lockfile_content(root, packages)
      end

      it "skips it and leaves unreached packages out" do
        expect(production_by_key(content)).to eq("a" => true)
      end
    end
  end
end
