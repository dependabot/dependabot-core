# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/package/npm_package_json"

RSpec.describe Dependabot::Package::NpmPackageJson do
  extend T::Sig

  sig { returns(Dependabot::Package::NpmPackageJson) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:document) { described_class.from_file(file) }

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(Dependabot::DependencyFile) }
  let(:file) { Dependabot::DependencyFile.new(name: "nested/package.json", content: data.to_json) }

  sig { returns(T::Hash[String, Object]) }
  let(:data) do
    {
      "workspaces" => { "packages" => ["packages/*"], "nohoist" => ["**/example"], "unused" => false },
      "dependencies" => { "local" => "file:../local", "ignored" => false },
      "resolutions" => { "example/**/local" => "file:../local" }
    }
  end
  # rubocop:enable RSpec/ScatteredLet

  it "decodes workspace packages and nohoist in order without consuming other fields" do
    expect(document.workspace_patterns).to eq(["packages/*", "**/example"])
  end

  context "with array workspaces" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "workspaces" => ["packages/*", "!packages/excluded"] } }

    it "keeps exclusion patterns unchanged" do
      expect(document.workspace_patterns).to eq(["packages/*", "!packages/excluded"])
    end
  end

  context "with a malformed workspace pattern" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "workspaces" => ["packages/*", false], "dependencies" => [] } }

    it "reports the file and selected workspace element" do
      expect { document.workspace_patterns }
        .to raise_error(TypeError, "#{file.path}: workspaces[1] must be a string")
    end
  end

  context "with a malformed nohoist pattern" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "workspaces" => { "packages" => ["packages/*"], "nohoist" => [false] } } }

    it "reports the original field and index" do
      expect { document.workspace_patterns }
        .to raise_error(TypeError, "#{file.path}: workspaces.nohoist[0] must be a string")
    end
  end

  context "with nested object-form workspace patterns" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "workspaces" => { "packages" => [nil, ["packages/*", false]] } } }

    it "retains original indexes before flattening and skipping nil" do
      expect { document.workspace_patterns }
        .to raise_error(TypeError, "#{file.path}: workspaces.packages[1][1] must be a string")
    end
  end

  context "with tolerated object-form workspace values" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "workspaces" => { "packages" => [nil, ["packages/*"]], "nohoist" => "**/example" } } }

    it "preserves flattening, nil skips and scalar patterns" do
      expect(document.workspace_patterns).to eq(["packages/*", "**/example"])
    end
  end

  it "returns only string dependency requirements for discovery" do
    expect(document.dependency_requirements("dependencies")).to eq("local" => "file:../local")
    expect(document.dependency_requirements("devDependencies")).to eq({})
  end

  describe "library metadata" do
    context "with a valid library manifest" do
      sig { returns(T::Hash[String, Object]) }
      let(:data) do
        { "name" => "@scope/example", "version" => "not-validated", "private" => false, "description" => "" }
      end

      it "exposes the name and preserves Ruby truthiness without validating versions" do
        expect(document.name_for_library_detection).to eq("@scope/example")
        expect(document.version?).to be(true)
        expect(document.private?).to be(false)
        expect(document.description?).to be(true)
        expect(document.description).to eq("")
      end
    end

    context "with a non-string name" do
      sig { returns(T::Hash[String, Object]) }
      let(:data) { { "name" => false } }

      it "keeps the tolerant name reader and rejects the library name with context" do
        expect(document.name).to be_nil
        expect { document.name_for_library_detection }
          .to raise_error(TypeError, "#{file.path}: name must be a string")
      end
    end

    context "with a nil name and malformed description" do
      sig { returns(T::Hash[String, Object]) }
      let(:data) { { "name" => nil, "description" => { "private" => "unused" } } }

      it "leaves null names and unconsumed descriptions alone" do
        expect(document.name_for_library_detection).to be_nil
        expect(document.description?).to be(true)
        expect { document.description }
          .to raise_error(TypeError, "#{file.path}: description must be a string")
      end
    end
  end

  context "with a malformed dependency section" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "dependencies" => false } }

    it "preserves discovery's rejection of non-object sections" do
      expect { document.dependency_requirements("dependencies") }
        .to raise_error(TypeError, "#{file.path}: dependencies must be an object")
    end
  end

  context "with a non-string resolution" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { super().merge("resolutions" => { "local" => "file:../local", "comment" => false }) }

    it "keeps valid resolutions and reports the skipped entry" do
      expect(Dependabot.logger).to receive(:warn)
        .with('File fetcher: Skipping dependency "comment" with value: "false"')

      expect(document.resolutions).to eq("local" => "file:../local")
    end
  end
end
