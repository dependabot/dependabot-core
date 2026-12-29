# typed: false
# frozen_string_literal: true

# Sorbet cannot resolve the child-context-only files fixture and instance calls in generated examples.

require "spec_helper"
require "dependabot/bun"

RSpec.describe Dependabot::Bun::FileParser do
  let(:credentials) do
    [Dependabot::Credential.new(
      {
        "type" => "git_source",
        "host" => "github.com",
        "username" => "x-access-token",
        "password" => "token"
      }
    )]
  end
  let(:source) do
    Dependabot::Source.new(
      provider: "github",
      repo: "gocardless/bump",
      directory: "/"
    )
  end
  let(:parser) do
    described_class.new(
      dependency_files: files,
      source: source,
      credentials: credentials
    )
  end

  describe ".each_dependency compatibility" do
    it "keeps raw values and section order for updater callers" do
      json = {
        "dependencies" => { "first" => "1.0.0", "raw" => { "version" => "2.0.0" }, "missing" => nil },
        "devDependencies" => { "first" => "3.0.0" }
      }
      yielded = []

      described_class.each_dependency(json) { |name, requirement, type| yielded << [name, requirement, type] }

      expect(yielded).to eq(
        [
          ["first", "1.0.0", "dependencies"],
          ["raw", { "version" => "2.0.0" }, "dependencies"],
          ["missing", nil, "dependencies"],
          ["first", "3.0.0", "devDependencies"]
        ]
      )
    end

    it "allows callbacks to change the original dependency map" do
      json = { "dependencies" => { "first" => "1.0.0", "second" => "2.0.0" } }
      yielded = []

      described_class.each_dependency(json) do |name, requirement, type|
        yielded << requirement
        json[type]["second"] = "3.0.0" if name == "first"
      end

      expect(yielded).to eq(["1.0.0", "3.0.0"])
      expect(json["dependencies"]["second"]).to eq("3.0.0")
    end
  end

  describe "package.json read boundaries" do
    let(:manifest) { { "name" => "root", "dependencies" => { "chalk" => "0.3.0" } } }
    let(:manifest_content) { JSON.dump(manifest) }
    let(:package_file) { Dependabot::DependencyFile.new(name: "package.json", content: manifest_content) }
    let(:files) { [package_file] }

    it "parses an exact dependency without a lockfile" do
      expect(parser.parse.map(&:name)).to eq(["chalk"])
    end

    context "with non-string and workspace/catalog requirements" do
      let(:manifest) do
        {
          "dependencies" => {
            "chalk" => "0.3.0",
            "raw" => { "version" => "1.0.0" },
            "missing" => nil,
            "workspace" => "workspace:*",
            "catalog" => "catalog:testing"
          }
        }
      end

      it "keeps only the registry dependency" do
        expect(parser.parse.map(&:name)).to eq(["chalk"])
      end
    end

    context "with an empty requirement" do
      let(:manifest) { { "dependencies" => { "chalk" => "" } } }

      it "retains wildcard normalization" do
        dependency = parser.parse.find { |dep| dep.name == "chalk" }

        expect(dependency.requirements.first.requirement_string).to eq("*")
      end
    end

    context "with malformed dependency containers" do
      let(:manifest) { { "dependencies" => [["chalk", "0.3.0"]] } }

      it "rejects the container with file and field context" do
        expect { parser.parse }
          .to raise_error(TypeError, "#{package_file.path}: dependencies must be an object")
      end
    end

    context "with a flat manifest and malformed dependencies" do
      let(:manifest) { { "flat" => true, "dependencies" => [] } }

      it "skips the manifest before inspecting dependencies" do
        expect(parser.parse).to be_empty
      end
    end

    context "with missing, null, and false dependency sections" do
      let(:manifest) { { "dependencies" => nil, "devDependencies" => false } }

      it "finds no dependencies" do
        expect(parser.parse).to be_empty
      end
    end

    context "with a workspace package" do
      let(:manifest) { { "dependencies" => { "chalk" => "0.3.0", "member" => "1.0.0" } } }
      let(:member_name) { "member" }
      let(:files) do
        [
          package_file,
          Dependabot::DependencyFile.new(
            name: "packages/member/package.json",
            content: JSON.dump("name" => member_name)
          )
        ]
      end

      it "excludes the workspace package from registry updates" do
        expect(parser.parse.map(&:name)).to eq(["chalk"])
      end

      context "with a non-string workspace name" do
        let(:member_name) { 123 }

        it "does not match the dependency name" do
          expect(parser.parse.map(&:name)).to contain_exactly("chalk", "member")
        end
      end
    end

    context "when a dependency is declared in a support file as well" do
      let(:manifest) { { "name" => "root", "dependencies" => { "chalk" => "1.0.0", "debug" => "2.0.0" } } }
      let(:support_file) do
        Dependabot::DependencyFile.new(
          name: "../shared/package.json",
          content: JSON.dump(
            "name" => "shared",
            "dependencies" => { "chalk" => "2.0.0", "lodash" => "4.0.0" }
          ),
          support_file: true
        )
      end
      let(:files) { [package_file, support_file] }

      it "keeps the dependency with only the requirement of the file that is updated" do
        chalk = parser.parse.find { |dep| dep.name == "chalk" }

        expect(chalk.requirements.map { |req| [req.file, req.requirement_string] })
          .to eq([["package.json", "1.0.0"]])
        expect(chalk.version).to eq("1.0.0")
      end

      it "removes support-file declarations from all versions" do
        chalk = parser.parse.find { |dep| dep.name == "chalk" }
        version_requirements = chalk.metadata[:all_versions].map(&:requirements).map do |requirements|
          requirements.map { |req| [req.file, req.requirement_string] }
        end

        expect(version_requirements).to eq([[["package.json", "1.0.0"]]])
      end

      it "leaves out a dependency that is only declared in the support file" do
        expect(parser.parse.map(&:name)).to contain_exactly("chalk", "debug")
      end

      context "with a bun.lock that has other copies of the dependency" do
        # bun.lock resolves every declaration of chalk to its top-level entry; debug has its own copy at 1.0.0
        let(:manifest) { { "name" => "root", "dependencies" => { "chalk" => "2.0.0", "debug" => "2.0.0" } } }
        let(:support_file) do
          Dependabot::DependencyFile.new(
            name: "../shared/package.json",
            content: JSON.dump("name" => "shared", "dependencies" => { "chalk" => "^2.0.0" }),
            support_file: true
          )
        end
        let(:lockfile) do
          Dependabot::DependencyFile.new(
            name: "bun.lock",
            content: <<~JSONC
              {
                "lockfileVersion": 1,
                "workspaces": {
                  "": { "name": "root", "dependencies": { "chalk": "2.0.0", "debug": "2.0.0" } },
                },
                "packages": {
                  "chalk": ["chalk@2.0.0", "", {}, "sha512-a"],
                  "debug": ["debug@2.0.0", "", { "dependencies": { "chalk": "1.0.0" } }, "sha512-b"],
                  "debug/chalk": ["chalk@1.0.0", "", {}, "sha512-c"],
                }
              }
            JSONC
          )
        end
        let(:files) { [package_file, support_file, lockfile] }

        it "keeps the locked copies, without the support file's requirement" do
          chalk = parser.parse.find { |dep| dep.name == "chalk" }
          versions = chalk.metadata[:all_versions].to_h do |version|
            [version.version, version.requirements.map { |req| [req.file, req.requirement_string] }]
          end

          expect(chalk.version).to eq("2.0.0")
          expect(versions).to eq("2.0.0" => [["package.json", "2.0.0"]], "1.0.0" => [])
        end
      end
    end

    context "with invalid JSON" do
      let(:manifest_content) { "{" }

      it "preserves the parsing error for dependency extraction" do
        expect { parser.parse }.to raise_error(JSON::ParserError)
      end

      it "preserves the file error for package-manager detection" do
        expect { parser.ecosystem }.to raise_error(Dependabot::DependencyFileNotParseable)
      end
    end
  end

  describe "inheritance" do
    require_common_spec "file_parsers/shared_examples_for_file_parsers"

    it_behaves_like "a dependency file parser"
  end

  describe "#ecosystem" do
    let(:files) { project_dependency_files("javascript/exact_version_requirements_no_lockfile") }

    before do
      allow(Dependabot::Bun::Helpers).to receive_messages(
        bun_version: "1.1.39",
        node_version: "20.0.0"
      )
    end

    it "builds package-manager metadata from the typed manifest config" do
      expect(parser.ecosystem.package_manager.name).to eq("bun")
    end
  end

  describe "parse" do
    subject(:dependencies) { parser.parse }

    describe "top level dependencies" do
      subject(:top_level_dependencies) { dependencies.select(&:top_level?) }

      context "with no lockfile" do
        let(:files) { project_dependency_files("javascript/exact_version_requirements_no_lockfile") }

        its(:length) { is_expected.to eq(3) }

        describe "the first dependency" do
          subject { top_level_dependencies.first }

          it { is_expected.to be_a(Dependabot::Dependency) }
          its(:name) { is_expected.to eq("chalk") }
          its(:version) { is_expected.to eq("0.3.0") }
        end
      end

      context "with no lockfile, and non exact requirements" do
        let(:files) { project_dependency_files("javascript/file_version_requirements_no_lockfile") }

        its(:length) { is_expected.to eq(0) }
      end

      context "with array workspaces and no catalogs" do
        let(:files) { project_dependency_files("bun/simple_workspace_v0") }

        it "parses the workspace manifests" do
          expect(top_level_dependencies.map(&:name)).to contain_exactly("etag", "lodash", "chalk")
        end
      end

      context "with catalogs under workspaces" do
        let(:files) { project_dependency_files("bun/catalog_workspace") }

        it "parses the default catalog" do
          dependency = top_level_dependencies.find { |d| d.name == "is-number" }

          expect(dependency.version).to eq("6.0.0")
          expect(dependency.requirements).to eq(
            [{
              requirement: "^6.0.0",
              file: "package.json",
              groups: ["dependencies"],
              source: nil,
              metadata: { catalog: "default" }
            }]
          )
        end

        it "parses named catalogs" do
          dependency = top_level_dependencies.find { |d| d.name == "etag" }

          expect(dependency.version).to eq("1.0.1")
          expect(dependency.requirements).to eq(
            [{
              requirement: "1.0.1",
              file: "package.json",
              groups: ["devDependencies"],
              source: nil,
              metadata: { catalog: "testing" }
            }]
          )
        end

        it "classifies catalog dependencies from their workspace usage" do
          is_number = top_level_dependencies.find { |dependency| dependency.name == "is-number" }
          etag = top_level_dependencies.find { |dependency| dependency.name == "etag" }

          expect(is_number).to be_production
          expect(etag.requirements.first.groups).to eq(["devDependencies"])
          expect(etag).not_to be_production
        end
      end

      context "when a catalog entry is used in multiple workspace groups" do
        let(:root_manifest) do
          Dependabot::DependencyFile.new(
            name: "package.json",
            content: JSON.dump("workspaces" => { "catalog" => { "shared" => "1.0.0" } })
          )
        end
        let(:development_manifest) do
          Dependabot::DependencyFile.new(
            name: "packages/development/package.json",
            content: JSON.dump("devDependencies" => { "shared" => "catalog:" })
          )
        end
        let(:production_manifest) do
          Dependabot::DependencyFile.new(
            name: "packages/production/package.json",
            content: JSON.dump("dependencies" => { "shared" => "catalog:" })
          )
        end

        def dependency_for(files)
          described_class.new(
            dependency_files: files,
            source: source,
            credentials: credentials
          ).parse.find { |dependency| dependency.name == "shared" }
        end

        it "keeps production classification when the development manifest is visited first" do
          dependency = dependency_for([root_manifest, development_manifest, production_manifest])

          expect(dependency.requirements.first.groups).to eq(["dependencies"])
          expect(dependency).to be_production
        end

        it "keeps production classification when the production manifest is visited first" do
          dependency = dependency_for([root_manifest, production_manifest, development_manifest])

          expect(dependency.requirements.first.groups).to eq(["dependencies"])
          expect(dependency).to be_production
        end

        it "treats optionalDependencies as a production use" do
          optional_manifest = Dependabot::DependencyFile.new(
            name: "packages/optional/package.json",
            content: JSON.dump("optionalDependencies" => { "shared" => "catalog:" })
          )
          dependency = dependency_for([root_manifest, development_manifest, optional_manifest])

          expect(dependency.requirements.first.groups).to eq(["optionalDependencies"])
          expect(dependency).to be_production
        end
      end

      context "with a root catalog and array workspaces" do
        let(:files) { project_dependency_files("bun/catalog_top_level") }

        it "parses the root catalog" do
          dependency = top_level_dependencies.find { |d| d.name == "is-number" }

          expect(dependency.version).to eq("6.0.0")
          expect(dependency.requirements).to eq(
            [{
              requirement: "6.0.0",
              file: "package.json",
              groups: ["dependencies"],
              source: nil,
              metadata: { catalog: "default" }
            }]
          )
        end
      end

      context "with catalogs.default and a package in two named catalogs" do
        let(:files) { project_dependency_files("bun/catalog_named") }

        it "parses catalogs.default as the default catalog" do
          dependency = top_level_dependencies.find { |d| d.name == "is-number" }

          expect(dependency.requirements.map(&:metadata)).to eq([{ catalog: "default" }])
        end

        it "keeps the requirement from each catalog" do
          dependency = top_level_dependencies.find { |d| d.name == "etag" }

          expect(dependency.requirements.map { |r| [r.requirement, r.metadata] }).to contain_exactly(
            ["1.0.1", { catalog: "legacy" }],
            ["1.7.0", { catalog: "current" }]
          )
        end
      end

      context "with catalog fields both at the root and under workspaces" do
        let(:files) do
          [
            Dependabot::DependencyFile.new(
              name: "package.json",
              content: JSON.dump(
                "workspaces" => { "packages" => ["packages/*"], "catalog" => { "is-number" => "7.0.0" } },
                "catalog" => { "etag" => "1.8.1" }
              )
            )
          ]
        end

        it "reads only the workspaces fields, as Bun does" do
          expect(top_level_dependencies.map { |d| [d.name, d.version] }).to eq([["is-number", "7.0.0"]])
        end
      end

      context "with an aliased dependency" do
        let(:files) { project_dependency_files("bun/aliased_dependency") }

        it "doesn't include the aliased dependency" do
          expect(top_level_dependencies.map(&:name)).to eq(["etag"])
          expect(dependencies.map(&:name)).not_to include("my-fetch-factory")
        end

        it "includes the real package from the lockfile" do
          expect(dependencies.map(&:name)).to include("fetch-factory")
        end
      end
    end
  end

  describe "alias detection" do
    let(:files) { project_dependency_files("bun/aliased_dependency") }

    it "detects the npm alias protocol in a requirement" do
      expect(parser.send(:alias_package?, "npm:fetch-factory@0.0.1")).to be(true)
      expect(parser.send(:alias_package?, "npm:@scope/pkg@^1.0.0")).to be(true)
      expect(parser.send(:alias_package?, "^0.0.1")).to be(false)
    end

    it "detects a yarn-style alias in a name" do
      expect(parser.send(:aliased_package_name?, "my-fetch-factory@npm:fetch-factory")).to be(true)
      expect(parser.send(:aliased_package_name?, "fetch-factory")).to be(false)
    end
  end

  describe "missing package.json manifest file" do
    let(:child_class) do
      Class.new(described_class) do
        def check_required_files
          %w(manifest).each do |filename|
            next if get_original_file(filename)

            raise Dependabot::DependencyFileNotFound.new(
              nil,
              "package.json not found."
            )
          end
        end
      end
    end
    let(:parser_instance) do
      child_class.new(dependency_files: files, source: source)
    end
    let(:source) do
      Dependabot::Source.new(
        provider: "github",
        repo: "gocardless/bump",
        directory: "/"
      )
    end

    let(:gemfile) do
      Dependabot::DependencyFile.new(
        content: "a",
        name: "manifest",
        directory: "/path/to"
      )
    end
    let(:files) { [gemfile] }

    describe ".new" do
      context "when the required file is present" do
        let(:files) { [gemfile] }

        it "doesn't raise" do
          expect { parser_instance }.not_to raise_error
        end
      end

      context "when the required file is missing" do
        let(:files) { [] }

        it "raises" do
          expect { parser_instance }.to raise_error(Dependabot::DependencyFileNotFound)
        end
      end
    end

    describe "#get_original_file" do
      subject { parser_instance.send(:get_original_file, filename) }

      context "when the requested file is present" do
        let(:filename) { "manifest" }

        it { is_expected.to eq(gemfile) }
      end

      context "when the requested file is not present" do
        let(:filename) { "package.json" }

        it { is_expected.to be_nil }
      end
    end
  end
end
