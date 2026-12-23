# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/npm_and_yarn/dependency_grapher"

RSpec.describe Dependabot::NpmAndYarn::DependencyGrapher::NpmRelationshipResolver do
  extend T::Sig

  sig { returns(T::Hash[String, T::Array[String]]) }
  subject(:relationships) { described_class.new(lockfile).relationships }

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(Dependabot::DependencyFile) }
  let(:lockfile) { Dependabot::DependencyFile.new(name: "nested/package-lock.json", content: data.to_json) }

  sig { returns(T::Hash[String, Object]) }
  let(:data) do
    {
      "packages" => {
        "" => { "dependencies" => { "parent" => "*" } },
        "node_modules/parent" => { "version" => "1.0", "dependencies" => { "alias" => false } },
        "node_modules/parent/node_modules/alias" => { "name" => "actual", "version" => "2.0" },
        "node_modules/alias" => { "version" => "3.0" },
        "unused" => false,
        "unused_truthy" => 42
      }
    }
  end
  # rubocop:enable RSpec/ScatteredLet

  it "resolves nested aliases without interpreting requirement values or unused entries" do
    expect(relationships).to eq("parent@1.0" => ["actual@2.0"])
  end

  context "with optionalDependencies" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) do
      {
        "packages" => {
          "" => { "dependencies" => { "pg" => "^8.0.0", "opt-only" => "^1.0.0" } },
          "node_modules/pg" => {
            "version" => "8.23.0",
            "dependencies" => { "pg-pool" => "^3.7.0" },
            "optionalDependencies" => { "pg-cloudflare" => "^1.1.1", "not-installed" => "^1.0.0" }
          },
          "node_modules/pg-pool" => { "version" => "3.7.0" },
          "node_modules/pg-cloudflare" => { "version" => "1.1.1" },
          "node_modules/opt-only" => {
            "version" => "1.0.0",
            "optionalDependencies" => { "pg-cloudflare" => "^1.1.1" }
          }
        }
      }
    end

    it "includes installed optionalDependencies and skips uninstalled ones" do
      expect(relationships).to eq(
        "pg@8.23.0" => %w(pg-pool@3.7.0 pg-cloudflare@1.1.1),
        "opt-only@1.0.0" => %w(pg-cloudflare@1.1.1)
      )
    end
  end

  context "with the same package version installed at multiple node_modules paths" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) do
      {
        "packages" => {
          "node_modules/shared" => { "version" => "1.0.0", "dependencies" => { "dep" => "^1.0.0" } },
          "node_modules/dep" => { "version" => "1.0.0" },
          "node_modules/other/node_modules/shared" => { "version" => "1.0.0", "dependencies" => { "dep" => "^1.0.0" } },
          "node_modules/other/node_modules/dep" => { "version" => "1.1.0" }
        }
      }
    end

    it "merges and deduplicates children across paths instead of overwriting" do
      expect(relationships).to eq("shared@1.0.0" => %w(dep@1.0.0 dep@1.1.0))
    end
  end

  context "with a malformed selected version" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) do
      {
        "packages" => {
          "node_modules/parent" => { "version" => "1.0", "dependencies" => { "child" => "*" } },
          "node_modules/child" => { "version" => false }
        }
      }
    end

    it "reports the field and lockfile rather than emitting an invalid graph identifier" do
      expect { relationships }
        .to raise_error(Dependabot::DependencyFileNotParseable, /version/) do |error|
        expect(error.file_path).to eq(lockfile.path)
      end
    end
  end

  context "with a malformed dependency map" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) do
      { "packages" => { "node_modules/parent" => { "version" => "1.0", "dependencies" => 42 } } }
    end

    it "reports the consumed map and lockfile path" do
      expect { relationships }
        .to raise_error(Dependabot::DependencyFileNotParseable, /dependencies.*must be an object/) do |error|
        expect(error.file_path).to eq(lockfile.path)
      end
    end
  end

  context "with a malformed selected alias name" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) do
      {
        "packages" => {
          "node_modules/parent" => { "version" => "1.0", "dependencies" => { "alias" => "*" } },
          "node_modules/alias" => { "name" => 42, "version" => "2.0" }
        }
      }
    end

    it "reports the consumed name and lockfile path" do
      expect { relationships }
        .to raise_error(Dependabot::DependencyFileNotParseable, /name.*must be a string/) do |error|
        expect(error.file_path).to eq(lockfile.path)
      end
    end
  end

  context "with a malformed alias name on an unused row" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) do
      {
        "packages" => {
          "node_modules/parent" => { "version" => "1.0", "dependencies" => { "alias" => "*" } },
          "node_modules/alias" => { "name" => "actual", "version" => "2.0" },
          "node_modules/unused" => { "name" => 42, "version" => "3.0" }
        }
      }
    end

    it "retains lazy name validation" do
      expect(relationships).to eq("parent@1.0" => ["actual@2.0"])
    end
  end

  context "with a malformed parent name" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "packages" => packages } }

    sig { returns(T::Hash[String, Object]) }
    let(:packages) do
      {
        "node_modules/kept" => { "version" => "1.0", "dependencies" => { "child" => "*" } },
        "node_modules/child" => { "version" => "2.0" },
        "node_modules/unused" => { "name" => 42, "version" => "3.0", "dependencies" => { "missing" => "*" } }
      }
    end
    # rubocop:enable RSpec/ScatteredLet

    it "keeps valid relationships when every child of the malformed row is missing" do
      expect(relationships).to eq("kept@1.0" => ["child@2.0"])
    end

    context "with a versionless child" do
      before { packages["node_modules/missing"] = {} }

      it "skips the parent name when the child is skipped" do
        expect(relationships).to eq("kept@1.0" => ["child@2.0"])
      end
    end

    context "with a usable child" do
      before { packages["node_modules/missing"] = { "version" => "4.0" } }

      it "still reports a malformed parent name that would be emitted" do
        expect { relationships }
          .to raise_error(Dependabot::DependencyFileNotParseable, /unused.*name.*must be a string/) do |error|
          expect(error.file_path).to eq(lockfile.path)
        end
      end
    end
  end

  context "with a modern malformed parent version" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "packages" => packages } }

    sig { returns(Object) }
    let(:parent_version) { 42 }

    sig { returns(T::Hash[String, Object]) }
    let(:packages) do
      {
        "node_modules/kept" => { "version" => "1.0", "dependencies" => { "child" => "*" } },
        "node_modules/child" => { "version" => "2.0" },
        "node_modules/unused" => { "version" => parent_version, "dependencies" => { "missing" => "*" } }
      }
    end
    # rubocop:enable RSpec/ScatteredLet

    it "keeps valid relationships when every child of the malformed row is missing" do
      expect(relationships).to eq("kept@1.0" => ["child@2.0"])
    end

    context "with a versionless child" do
      before { packages["node_modules/missing"] = {} }

      it "skips a parent version that would not be emitted" do
        expect(relationships).to eq("kept@1.0" => ["child@2.0"])
      end
    end

    context "without a parent version" do
      sig { returns(Object) }
      let(:parent_version) { nil }

      before { packages["node_modules/missing"] = { "version" => false } }

      it "skips the parent before decoding its child" do
        expect(relationships).to eq("kept@1.0" => ["child@2.0"])
      end
    end

    context "with an empty parent version" do
      sig { returns(Object) }
      let(:parent_version) { "" }

      before { packages["node_modules/missing"] = { "version" => false } }

      it "skips the parent before decoding its child" do
        expect(relationships).to eq("kept@1.0" => ["child@2.0"])
      end
    end

    context "with a usable child" do
      before { packages["node_modules/missing"] = { "version" => "4.0" } }

      it "still reports a malformed parent version that would be emitted" do
        expect { relationships }
          .to raise_error(Dependabot::DependencyFileNotParseable, /unused.*version/) do |error|
          expect(error.file_path).to eq(lockfile.path)
        end
      end
    end
  end

  context "with a legacy malformed parent version" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(Object) }
    let(:parent_version) { 42 }

    sig { returns(T::Hash[String, Object]) }
    let(:child_data) { {} }

    sig { returns(T::Hash[String, Object]) }
    let(:data) do
      {
        "dependencies" => {
          "kept" => { "version" => "1.0", "dependencies" => { "child" => { "version" => "2.0" } } },
          "unused" => { "version" => parent_version, "dependencies" => { "missing" => child_data } }
        }
      }
    end
    # rubocop:enable RSpec/ScatteredLet

    it "keeps valid relationships when every child of the malformed row is skipped" do
      expect(relationships).to eq("kept@1.0" => ["child@2.0"])
    end

    context "with malformed descendants" do
      sig { returns(T::Hash[String, Object]) }
      let(:child_data) { { "version" => false, "dependencies" => { "leaf" => { "version" => "3.0" } } } }

      context "without a parent version" do
        sig { returns(Object) }
        let(:parent_version) { nil }

        it "skips the parent without decoding or recursing into its descendants" do
          expect(relationships).to eq("kept@1.0" => ["child@2.0"])
        end
      end

      context "with an empty parent version" do
        sig { returns(Object) }
        let(:parent_version) { "" }

        it "skips the parent without decoding or recursing into its descendants" do
          expect(relationships).to eq("kept@1.0" => ["child@2.0"])
        end
      end
    end

    context "with a usable child" do
      sig { returns(T::Hash[String, Object]) }
      let(:child_data) { { "version" => "4.0" } }

      it "still reports a malformed parent version that would be emitted" do
        expect { relationships }
          .to raise_error(Dependabot::DependencyFileNotParseable, /unused.*version/) do |error|
          expect(error.file_path).to eq(lockfile.path)
        end
      end
    end
  end

  context "with a non-object nearest child" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) do
      {
        "packages" => {
          "node_modules/parent" => { "version" => "1.0", "dependencies" => { "child" => "*" } },
          "node_modules/parent/node_modules/child" => false,
          "node_modules/child" => { "version" => "3.0" }
        }
      }
    end

    it "does not fall through a present skipped entry to a different hoisted version" do
      expect(relationships).to eq({})
    end
  end

  context "with a malformed consumed child entry" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) do
      {
        "packages" => {
          "node_modules/parent" => { "version" => "1.0", "dependencies" => { "child" => "*" } },
          "node_modules/child" => 42
        }
      }
    end

    it "does not silently drop an invalid selected graph edge" do
      expect { relationships }
        .to raise_error(Dependabot::DependencyFileNotParseable, /child.*object/)
    end
  end

  context "with legacy nested entries" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) do
      {
        "packages" => {},
        "dependencies" => {
          "parent" => {
            "version" => "1.0",
            "dependencies" => {
              "child" => { "version" => "2.0", "dependencies" => { "leaf" => { "version" => "3.0" } } },
              "ignored" => false,
              "ignored_truthy" => 42
            }
          }
        }
      }
    end

    it "retains recursively nested legacy graph edges" do
      expect(relationships).to eq("parent@1.0" => ["child@2.0"], "child@2.0" => ["leaf@3.0"])
    end
  end
end
