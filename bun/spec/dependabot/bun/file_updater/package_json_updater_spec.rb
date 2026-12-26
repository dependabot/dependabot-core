# typed: false
# frozen_string_literal: true

# Sorbet cannot resolve the child-context-only content fixture used by the parent package_json fixture.

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/bun/file_updater/package_json_updater"

RSpec.describe Dependabot::Bun::FileUpdater::PackageJsonUpdater do
  extend T::Sig

  describe "#updated_package_json" do
    subject(:updated_content) do
      described_class.new(package_json: package_json, dependencies: [dependency]).updated_package_json.content
    end

    let(:package_json) { Dependabot::DependencyFile.new(name: "package.json", content: content) }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: dependency_name,
        version: version,
        previous_version: previous_version,
        package_manager: "bun",
        requirements: [catalog_requirement(requirement)],
        previous_requirements: [catalog_requirement(previous_requirement)]
      )
    end
    let(:dependency_name) { "is-number" }
    let(:catalog) { "default" }
    let(:previous_version) { "6.0.0" }
    let(:version) { "7.0.0" }
    let(:previous_requirement) { "^6.0.0" }
    let(:requirement) { "^7.0.0" }
    let(:source) { nil }

    sig { params(requirement: T.nilable(String)).returns(T::Hash[Symbol, T.anything]) }
    def catalog_requirement(requirement)
      { file: "package.json", requirement: requirement, groups: ["dependencies"], source: source,
        metadata: { catalog: catalog } }
    end

    context "with a regular dependency whose section has a value with backslashes" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "is-number",
          version: "7.0.0",
          previous_version: "6.0.0",
          package_manager: "bun",
          requirements: [{ file: "package.json", requirement: "^7.0.0", groups: ["dependencies"], source: nil }],
          previous_requirements: [{ file: "package.json", requirement: "^6.0.0", groups: ["dependencies"],
                                    source: nil }]
        )
      end
      let(:content) do
        <<~JSON
          {
            "dependencies": {
              "is-number": "^6.0.0",
              "shared": "file:..\\\\packages\\\\shared"
            }
          }
        JSON
      end

      it "updates the dependency and keeps the backslashes escaped" do
        expect(updated_content).to eq(content.sub('"is-number": "^6.0.0"', '"is-number": "^7.0.0"'))
        expect(JSON.parse(updated_content)["dependencies"]["shared"]).to eq("file:..\\packages\\shared")
      end
    end

    # The git declaration is matched up to the last quote on its line, so on a one-line section it includes the
    # sibling and its backslashes
    context "with a git dependency followed by a value with backslashes on the same line" do
      let(:git_source) { { type: "git", url: "https://github.com/jonschlinkert/is-number", branch: nil } }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "is-number",
          version: "a" * 40,
          previous_version: "b" * 40,
          package_manager: "bun",
          requirements: [{ file: "package.json", requirement: nil, groups: ["dependencies"],
                           source: git_source.merge(ref: "v7.0.0") }],
          previous_requirements: [{ file: "package.json", requirement: nil, groups: ["dependencies"],
                                    source: git_source.merge(ref: "v6.0.0") }]
        )
      end
      let(:content) do
        <<~JSON
          {
            "dependencies": { "is-number": "github:jonschlinkert/is-number#v6.0.0", "shared": "file:..\\\\packages\\\\shared" }
          }
        JSON
      end

      it "updates the reference and keeps the backslashes escaped" do
        expect(updated_content).to eq(content.sub("#v6.0.0", "#v7.0.0"))
        expect(JSON.parse(updated_content)["dependencies"]["shared"]).to eq("file:..\\packages\\shared")
      end
    end

    context "when a compact ignored root catalog precedes the workspaces catalog" do
      let(:content) do
        <<~JSON
          {
            "catalog": {"is-number":"^6.0.0"},
            "workspaces": {
              "packages": ["packages/*"],
              "catalog": { "is-number": "^6.0.0" }
            }
          }
        JSON
      end

      it "updates only the workspaces catalog" do
        expect(updated_content).to eq(content.sub('"is-number": "^6.0.0"', '"is-number": "^7.0.0"'))
      end
    end

    context "when the workspaces catalog is compact and the ignored root catalog is not" do
      let(:content) do
        <<~JSON
          {
            "catalog": { "is-number": "^6.0.0" },
            "workspaces": {"packages":["packages/*"],"catalog":{"is-number":"^6.0.0"}}
          }
        JSON
      end

      it "updates only the workspaces catalog" do
        expect(updated_content).to eq(content.sub('{"is-number":"^6.0.0"}', '{"is-number":"^7.0.0"}'))
      end
    end

    context "when another section declares the same requirement first with different formatting" do
      let(:content) do
        <<~JSON
          {
            "devDependencies": {"is-number":"^6.0.0"},
            "workspaces": ["packages/*"],
            "catalog": {
              "is-number": "^6.0.0"
            }
          }
        JSON
      end

      it "updates only the catalog entry" do
        expect(updated_content).to eq(content.sub('"is-number": "^6.0.0"', '"is-number": "^7.0.0"'))
      end
    end

    context "with extra spaces around the separator" do
      let(:content) do
        <<~JSON
          {
            "workspaces": ["packages/*"],
            "catalog": {
              "is-number"   :     "^6.0.0"
            }
          }
        JSON
      end

      it "keeps the spacing" do
        expect(updated_content).to eq(content.sub('"^6.0.0"', '"^7.0.0"'))
      end
    end

    context "with several entries on one line" do
      let(:content) do
        <<~JSON
          {
            "workspaces": ["packages/*"],
            "catalog": { "is-odd": "^6.0.0", "is-number": "^6.0.0", "is-even": "^6.0.0" }
          }
        JSON
      end

      it "updates only the dependency's entry" do
        expect(updated_content).to eq(content.sub('"is-number": "^6.0.0"', '"is-number": "^7.0.0"'))
      end
    end

    context "with a minified document and an ignored root catalog after the workspaces catalog" do
      let(:dependency_name) { "etag" }
      let(:catalog) { "testing" }
      let(:previous_version) { "1.0.1" }
      let(:version) { "1.8.1" }
      let(:previous_requirement) { "1.0.1" }
      let(:requirement) { "1.8.1" }
      let(:content) do
        '{"workspaces":{"catalogs":{"testing":{"etag":"1.0.1"}},"packages":["packages/*"]},' \
          '"catalogs":{"testing":{"etag":"1.0.1"}}}'
      end

      it "updates only the workspaces catalog" do
        expect(updated_content).to eq(content.sub('"etag":"1.0.1"', '"etag":"1.8.1"'))
      end
    end

    context "with catalogs declared before catalog and non-ASCII text before both" do
      let(:content) do
        <<~JSON
          {
            "description": "Shared catalogs — ☕",
            "workspaces": {
              "catalogs": { "default": { "is-odd": "^6.0.0" } },
              "catalog": { "is-number": "^6.0.0" },
              "packages": ["packages/*"]
            }
          }
        JSON
      end

      it "updates the default catalog entry" do
        expect(updated_content).to eq(content.sub('"is-number": "^6.0.0"', '"is-number": "^7.0.0"'))
      end
    end

    context "with a key written with an escape sequence" do
      let(:content) do
        <<~JSON
          {
            "workspaces": ["packages/*"],
            "catalog": { "is-\\u006eumber": "^6.0.0" }
          }
        JSON
      end

      it "updates the entry" do
        expect(updated_content).to eq(content.sub('"^6.0.0"', '"^7.0.0"'))
      end
    end

    context "with a compact git catalog entry" do
      let(:dependency_name) { "is-number" }
      let(:previous_version) { "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }
      let(:version) { "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" }
      let(:previous_requirement) { nil }
      let(:requirement) { nil }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: version,
          previous_version: previous_version,
          package_manager: "bun",
          requirements: [catalog_requirement(nil).merge(source: git_source("v7.0.0"))],
          previous_requirements: [catalog_requirement(nil).merge(source: git_source("v6.0.0"))]
        )
      end
      let(:content) do
        <<~JSON
          {
            "workspaces": ["packages/*"],
            "catalog": {"is-number":"github:jonschlinkert/is-number#v6.0.0"}
          }
        JSON
      end

      sig { params(ref: String).returns(T::Hash[Symbol, T.nilable(String)]) }
      def git_source(ref)
        { type: "git", url: "https://github.com/jonschlinkert/is-number", branch: nil, ref: ref }
      end

      it "updates the ref" do
        expect(updated_content).to eq(content.sub("#v6.0.0", "#v7.0.0"))
      end

      context "when the update moves it to the registry" do
        let(:dependency) do
          Dependabot::Dependency.new(
            name: dependency_name,
            version: "7.0.0",
            previous_version: previous_version,
            package_manager: "bun",
            requirements: [catalog_requirement("^7.0.0")],
            previous_requirements: [catalog_requirement(nil).merge(source: git_source("v6.0.0"))]
          )
        end

        it "replaces the git URL with the requirement" do
          expect(updated_content).to eq(content.sub("github:jonschlinkert/is-number#v6.0.0", "^7.0.0"))
        end
      end
    end

    context "with overrides" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: version,
          previous_version: previous_version,
          package_manager: "bun",
          requirements: requirements,
          previous_requirements: previous_requirements,
          metadata: metadata
        )
      end
      let(:requirements) { [] }
      let(:previous_requirements) { [] }
      let(:metadata) { {} }
      let(:content) { JSON.pretty_generate(manifest) }
      let(:manifest) { { overrides: { "is-number" => override } } }
      let(:override) { "6.0.0" }

      {
        "6.0.0" => "7.0.0", "^6.0.0" => "^7.0.0", "~6.0" => "~7.0", ">=6.0.0" => ">=6.0.0", "5.0.0" => "5.0.0",
        "latest" => "latest", "$is-number" => "$is-number", "npm:is-number@6.0.0" => "npm:is-number@6.0.0",
        "*" => "*", "<8" => "<8", "6.0.0 - 6.0.0" => "6.0.0 - 6.0.0", { "." => "6.0.0" } => { "." => "6.0.0" }
      }.each do |from, to|
        context "when one is #{from}" do
          let(:override) { from }

          it "changes it to #{to}" do
            expect(JSON.parse(updated_content)).to eq("overrides" => { "is-number" => to })
          end
        end
      end

      context "when the package is also declared" do
        let(:requirements) { [{ file: "package.json", requirement: "^7.0.0", groups: ["dependencies"], source: nil }] }
        let(:previous_requirements) do
          [{ file: "package.json", requirement: "^6.0.0", groups: ["dependencies"], source: nil }]
        end
        let(:manifest) { { dependencies: { "is-number" => "^6.0.0" }, overrides: { "is-number" => override } } }

        it "updates both" do
          expect(JSON.parse(updated_content))
            .to eq("dependencies" => { "is-number" => "^7.0.0" }, "overrides" => { "is-number" => "7.0.0" })
        end

        context "with an override that repeats its requirement" do
          let(:requirements) do
            [{ file: "package.json", requirement: "^6.0.1", groups: ["dependencies"], source: nil }]
          end
          let(:version) { "6.0.1" }
          let(:override) { "^6.0.0" }

          it "keeps them in step" do
            expect(JSON.parse(updated_content))
              .to eq("dependencies" => { "is-number" => "^6.0.1" }, "overrides" => { "is-number" => "^6.0.1" })
          end
        end

        context "when only the lockfile may change" do
          let(:requirements) { previous_requirements }
          let(:metadata) { { bun_lockfile_only: true } }

          it "leaves the override alone" do
            expect(updated_content).to eq(content)
          end
        end
      end

      context "when they are resolutions with paths" do
        let(:manifest) do
          { resolutions: { "**/is-number" => "6.0.0", "@types/is-number" => "6.0.0", "is-odd/is-number" => "6.0.0" } }
        end

        it "updates only those that apply to the package everywhere" do
          expect(JSON.parse(updated_content)["resolutions"])
            .to eq("**/is-number" => "7.0.0", "@types/is-number" => "6.0.0", "is-odd/is-number" => "6.0.0")
        end
      end

      context "when one for a parent has the same name and version" do
        let(:manifest) { { overrides: { "is-odd" => { "is-number" => "6.0.0" }, "is-number" => "6.0.0" } } }

        it "updates only the one that applies to the whole project" do
          expect(JSON.parse(updated_content)["overrides"])
            .to eq("is-odd" => { "is-number" => "6.0.0" }, "is-number" => "7.0.0")
        end
      end

      context "when there are resolutions next to them" do
        let(:manifest) { { overrides: {}, resolutions: { "is-number" => "6.0.0" } } }

        it "leaves the resolutions alone, as Bun ignores them" do
          expect(updated_content).to eq(content)
        end
      end

      context "when they aren't an object" do
        let(:manifest) { { overrides: ["is-number"] } }

        it "ignores them, as Bun does" do
          expect(updated_content).to eq(content)
        end
      end
    end
  end
end
