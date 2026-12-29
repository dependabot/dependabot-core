# typed: false
# frozen_string_literal: true

# Sorbet cannot resolve child-context-only files fixtures and callback-local helper methods.

require "spec_helper"
require "dependabot/source"
require "dependabot/dependency_file"
require "dependabot/npm_and_yarn"
require "dependabot/npm_and_yarn/file_parser"
require_common_spec "file_parsers/shared_examples_for_file_parsers"

RSpec.describe Dependabot::NpmAndYarn::FileParser do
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

  after do
    Dependabot::Experiments.reset!
  end

  it_behaves_like "a dependency file parser"

  describe "lockfile lookup presence" do
    let(:locked_entries) { { "chalk" => {} } }
    let(:files) do
      [
        Dependabot::DependencyFile.new(
          name: "package.json",
          content: { "dependencies" => { "chalk" => "1.0.0" } }.to_json
        ),
        Dependabot::DependencyFile.new(
          name: "package-lock.json",
          content: { "lockfileVersion" => 1, "dependencies" => locked_entries }.to_json
        )
      ]
    end

    it "does not use the manifest version for an unresolved locked entry" do
      expect(parser.parse).to be_empty
    end

    context "without a matching locked entry" do
      let(:locked_entries) { {} }

      it "uses the exact manifest version" do
        expect(parser.parse.first).to have_attributes(name: "chalk", version: "1.0.0")
      end
    end

    context "with malformed lookup data" do
      let(:locked_entries) { { "chalk" => { "version" => "1.0.0", "resolved" => false } } }

      it "reports the lockfile field" do
        expect { parser.parse }
          .to raise_error(Dependabot::DependencyFileNotParseable, /chalk\.resolved must be a string or nil/)
      end
    end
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

    it "allows callers to update the original dependency map during iteration" do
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

    context "with malformed dependency containers" do
      let(:manifest) { { "dependencies" => [["chalk", "0.3.0"]] } }

      it "rejects the container with file and field context" do
        expect { parser.parse }
          .to raise_error(TypeError, "#{package_file.path}: dependencies must be an object")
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

      context "with a lockfile-only version" do
        let(:files) do
          [
            package_file,
            support_file,
            Dependabot::DependencyFile.new(
              name: "package-lock.json",
              content: {
                "lockfileVersion" => 1,
                "dependencies" => {
                  "chalk" => {
                    "version" => "1.0.0",
                    "dependencies" => { "chalk" => { "version" => "0.5.0" } }
                  }
                }
              }.to_json
            )
          ]
        end

        it "preserves lockfile-only versions in all versions metadata" do
          chalk = parser.parse.find { |dep| dep.name == "chalk" }
          versions = chalk.metadata[:all_versions].to_h { |version| [version.version, version.requirements] }

          expect(versions.keys).to contain_exactly("0.5.0", "1.0.0")
          expect(versions["0.5.0"]).to be_empty
          expect(versions["1.0.0"].map(&:file)).to eq(["package.json"])
        end
      end

      context "when the support file has the lower version" do
        let(:manifest) { { "name" => "root", "dependencies" => { "chalk" => "2.0.0" } } }
        let(:support_file) do
          Dependabot::DependencyFile.new(
            name: "../shared/package.json",
            content: JSON.dump("name" => "shared", "dependencies" => { "chalk" => "1.0.0" }),
            support_file: true
          )
        end

        it "keeps the version of the file that is updated" do
          expect(parser.parse.find { |dep| dep.name == "chalk" }.version).to eq("2.0.0")
        end

        context "when the lockfile also has its own copy of that version" do
          # chalk 1.0.0 is installed for the support package and, independently, under debug
          let(:manifest) do
            {
              "name" => "root",
              "dependencies" => { "chalk" => "2.0.0", "debug" => "2.0.0", "shared" => "file:../shared" }
            }
          end
          let(:files) do
            [
              package_file,
              support_file,
              Dependabot::DependencyFile.new(
                name: "package-lock.json",
                content: {
                  "name" => "root",
                  "lockfileVersion" => 3,
                  "packages" => {
                    "" => { "name" => "root", "dependencies" => manifest["dependencies"] },
                    "../shared" => { "name" => "shared", "dependencies" => { "chalk" => "1.0.0" } },
                    "../shared/node_modules/chalk" => { "version" => "1.0.0" },
                    "node_modules/chalk" => { "version" => "2.0.0" },
                    "node_modules/debug" => { "version" => "2.0.0", "dependencies" => { "chalk" => "1.0.0" } },
                    "node_modules/debug/node_modules/chalk" => { "version" => "1.0.0" },
                    "node_modules/shared" => { "resolved" => "../shared", "link" => true }
                  }
                }.to_json
              )
            ]
          end

          it "keeps that version in all versions, without the support file's requirement" do
            chalk = parser.parse.find { |dep| dep.name == "chalk" }
            versions = chalk.metadata[:all_versions].to_h do |version|
              [version.version, version.requirements.map { |req| [req.file, req.requirement_string] }]
            end

            expect(versions).to eq("2.0.0" => [["package.json", "2.0.0"]], "1.0.0" => [])
          end

          context "when that copy is only used in development" do
            let(:manifest) do
              {
                "name" => "root",
                "dependencies" => { "chalk" => "2.0.0" },
                "devDependencies" => { "debug" => "2.0.0", "shared" => "file:../shared" }
              }
            end
            let(:files) do
              [
                package_file,
                support_file,
                Dependabot::DependencyFile.new(
                  name: "package-lock.json",
                  content: {
                    "name" => "root",
                    "lockfileVersion" => 3,
                    "packages" => {
                      "" => {
                        "name" => "root",
                        "dependencies" => manifest["dependencies"],
                        "devDependencies" => manifest["devDependencies"]
                      },
                      "../shared" => { "name" => "shared", "dev" => true, "dependencies" => { "chalk" => "1.0.0" } },
                      "../shared/node_modules/chalk" => { "version" => "1.0.0", "dev" => true },
                      "node_modules/chalk" => { "version" => "2.0.0" },
                      "node_modules/debug" => {
                        "version" => "2.0.0", "dev" => true, "dependencies" => { "chalk" => "1.0.0" }
                      },
                      "node_modules/debug/node_modules/chalk" => { "version" => "1.0.0", "dev" => true },
                      "node_modules/shared" => { "resolved" => "../shared", "link" => true, "dev" => true }
                    }
                  }.to_json
                )
              ]
            end

            it "keeps the lockfile's development-only metadata for that copy" do
              chalk = parser.parse.find { |dep| dep.name == "chalk" }
              copy = chalk.metadata[:all_versions].find { |version| version.version == "1.0.0" }

              expect(copy.subdependency_metadata).to eq([{ production: false }])
              expect(copy).not_to be_production
            end
          end
        end
      end
    end

    context "when the project is named like one of its own dependencies" do
      let(:manifest) { { "name" => "next", "dependencies" => { "next" => "13.3.0", "chalk" => "0.3.0" } } }

      it "parses it as a dependency from the registry, which npm installs like any other" do
        expect(parser.parse.map(&:name)).to contain_exactly("next", "chalk")
        expect(parser.parse.find { |dep| dep.name == "next" }.requirements.map(&:requirement_string))
          .to eq(["13.3.0"])
      end

      context "with a yarn lockfile" do
        let(:files) do
          [
            package_file,
            Dependabot::DependencyFile.new(name: "yarn.lock", content: "# yarn lockfile v1\n")
          ]
        end

        it "still leaves it out" do
          expect(parser.parse.map(&:name)).to eq(["chalk"])
        end
      end

      context "when another package in the workspace has that name" do
        let(:manifest) { { "name" => "root", "dependencies" => { "next" => "13.3.0", "chalk" => "0.3.0" } } }
        let(:files) do
          [
            package_file,
            Dependabot::DependencyFile.new(name: "packages/next/package.json", content: JSON.dump("name" => "next"))
          ]
        end

        it "still leaves it out, as it refers to that package" do
          expect(parser.parse.map(&:name)).to eq(["chalk"])
        end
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

  describe "#ecosystem" do
    let(:files) { project_dependency_files("npm6/simple") }

    before do
      allow(Dependabot::NpmAndYarn::Helpers).to receive(:node_version).and_return("24.15.0")
    end

    it "builds package-manager metadata from the typed manifest config" do
      expect(parser.ecosystem.package_manager.name).to eq("npm")
    end

    context "with npm-shrinkwrap.json fixtures" do
      let(:installed_npm) { "11.17.0" }

      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:package_manager_version).and_return(installed_npm)
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:package_manager_install)
      end

      after { Dependabot::NpmAndYarn::Helpers.npm_version_selector = nil }

      context "when both npm-shrinkwrap.json and package-lock.json exist" do
        let(:files) { project_dependency_files("npm8/shrinkwrap_and_package_lock") }

        it "gives npm-shrinkwrap.json precedence and routes the project to npm 11" do
          parser.ecosystem

          expect(Dependabot::NpmAndYarn::Helpers).to have_received(:package_manager_install)
            .with("npm", "11", env: nil)
          expect(Dependabot::NpmAndYarn::Helpers.npm_version_selector).to eq("11")
        end
      end

      context "when only a nested npm-shrinkwrap.json exists next to a root package-lock.json" do
        let(:installed_npm) { "12.2.0" }
        let(:files) { project_dependency_files("npm8/nested_shrinkwrap_root_package_lock") }

        it "does not route the whole project to npm 11" do
          parser.ecosystem

          expect(Dependabot::NpmAndYarn::Helpers).not_to have_received(:package_manager_install)
            .with("npm", "11", env: nil)
          expect(Dependabot::NpmAndYarn::Helpers.npm_version_selector).not_to eq("11")
        end
      end

      context "when engines.npm is open-ended" do
        let(:installed_npm) { "12.2.0" }
        let(:files) { project_dependency_files("npm8/shrinkwrap_engines_open_ended") }

        it "keeps the project on npm 11 instead of the npm 12 the range selects" do
          parser.ecosystem

          expect(Dependabot::NpmAndYarn::Helpers).to have_received(:package_manager_install)
            .with("npm", "11", env: nil)
          expect(Dependabot::NpmAndYarn::Helpers).not_to have_received(:package_manager_install)
            .with("npm", "12", env: nil)
        end
      end

      context "when engines.npm requires npm 12 or higher" do
        let(:files) { project_dependency_files("npm8/shrinkwrap_engines_npm12") }

        it "raises instead of ignoring the shrinkwrap or the engines range" do
          expect { parser.ecosystem }.to raise_error(Dependabot::ToolFeatureNotSupported)
          expect(Dependabot::NpmAndYarn::Helpers).not_to have_received(:package_manager_install)
        end
      end

      context "when packageManager pins npm 12 or higher" do
        let(:files) { project_dependency_files("npm8/shrinkwrap_pinned_npm12") }

        it "raises instead of running npm 12 against the shrinkwrap" do
          expect { parser.ecosystem }.to raise_error(Dependabot::ToolFeatureNotSupported)
          expect(Dependabot::NpmAndYarn::Helpers).not_to have_received(:package_manager_install)
        end
      end
    end

    context "when the manifest specifies an npm engine range" do
      let(:files) do
        [
          Dependabot::DependencyFile.new(
            name: "package.json",
            content: { "engines" => { "npm" => "^10" } }.to_json
          ),
          Dependabot::DependencyFile.new(
            name: "package-lock.json",
            content: { "lockfileVersion" => 3, "packages" => {} }.to_json
          )
        ]
      end

      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:package_manager_version).and_return("11.17.0")
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:package_manager_install)
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:register_npm_version_selector).and_call_original
      end

      around do |example|
        helpers = Dependabot::NpmAndYarn::Helpers
        previous_selector = helpers.npm_version_selector
        previous_directory_selector = helpers.npm_version_selector_for("/")

        begin
          example.run
        ensure
          helpers.npm_version_selector = previous_selector
          helpers.register_npm_version_selector("/", previous_directory_selector)
        end
      end

      it "activates the selected npm major for the update process" do
        parser.ecosystem

        expect(Dependabot::NpmAndYarn::Helpers).to have_received(:package_manager_install)
          .with("npm", "10", env: nil)
        expect(Dependabot::NpmAndYarn::Helpers.npm_version_selector).to eq("10")
        expect(Dependabot::NpmAndYarn::Helpers).to have_received(:register_npm_version_selector).with("/", "10")
      end

      it "does not register the npm selector for a subsequently parsed Yarn directory" do
        parser.ecosystem
        yarn_files = project_dependency_files("yarn/simple")
        yarn_parser = described_class.new(
          dependency_files: yarn_files,
          source: source,
          credentials: credentials
        )
        yarn_package_manager_helper = yarn_parser.send(:package_manager_helper)
        allow(yarn_parser).to receive(:package_manager_helper).and_return(yarn_package_manager_helper)
        expect(yarn_package_manager_helper).not_to receive(:setup)

        expect(yarn_parser.ecosystem.package_manager.name).to eq("yarn")

        Dependabot::NpmAndYarn::Helpers.activate_npm_version_selector(yarn_files)
        expect(Dependabot::NpmAndYarn::Helpers.npm_version_selector).to be_nil
      end
    end
  end

  describe "parse" do
    subject(:dependencies) { parser.parse }

    describe "top level dependencies" do
      subject(:top_level_dependencies) { dependencies.select(&:top_level?) }

      context "with no lockfile" do
        let(:files) { project_dependency_files("npm6/exact_version_requirements_no_lockfile") }

        its(:length) { is_expected.to eq(3) }

        describe "the first dependency" do
          subject { top_level_dependencies.first }

          it { is_expected.to be_a(Dependabot::Dependency) }
          its(:name) { is_expected.to eq("chalk") }
          its(:version) { is_expected.to eq("0.3.0") }
        end
      end

      context "with no lockfile, and non exact requirements" do
        let(:files) { project_dependency_files("generic/file_version_requirements_no_lockfile") }

        its(:length) { is_expected.to eq(0) }
      end

      context "with yarn `workspace:` requirements and no lockfile" do
        let(:files) { project_dependency_files("yarn/workspace_requirements_no_lockfile") }

        its(:length) { is_expected.to eq(0) }
      end

      context "with pnpm `catalog:` requirements and no lockfile" do
        let(:files) { project_dependency_files("pnpm/workspace_requirements_catalog") }

        its(:length) { is_expected.to eq(0) }
      end

      context "with a package-lock.json" do
        let(:files) { project_dependency_files("npm6/simple") }

        its(:length) { is_expected.to eq(2) }

        context "with a version specified" do
          describe "the first dependency" do
            subject { top_level_dependencies.first }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("fetch-factory") }
            its(:version) { is_expected.to eq("0.0.1") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^0.0.1",
                  file: "package.json",
                  groups: ["dependencies"],
                  source: { type: "registry", url: "https://registry.npmjs.org" }
                }]
              )
            end
          end
        end

        context "with a blank requirement" do
          let(:files) { project_dependency_files("npm6/blank_requirement") }

          describe "the first dependency" do
            subject { top_level_dependencies.first }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("fetch-factory") }
            its(:version) { is_expected.to eq("0.2.1") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "*",
                  file: "package.json",
                  groups: ["dependencies"],
                  source: { type: "registry", url: "https://registry.npmjs.org" }
                }]
              )
            end
          end
        end

        context "with an ignored hash requirement" do
          let(:files) { project_dependency_files("npm6/hash_requirement") }

          its(:length) { is_expected.to eq(2) }
        end

        context "when containing an empty version string for a sub-dep" do
          let(:files) { project_dependency_files("npm6/empty_version") }

          its(:length) { is_expected.to eq(2) }
        end

        context "when containing a version requirement string" do
          subject { dependencies.find { |d| d.name == "etag" } }

          let(:files) { project_dependency_files("npm6/invalid_version_requirement") }

          it { is_expected.to be_nil }
        end

        context "when containing URL versions (i.e., is from a bad version of npm)" do
          let(:files) { project_dependency_files("npm6/url_versions") }

          its(:length) { is_expected.to eq(1) }

          describe "the first dependency" do
            subject { top_level_dependencies.first }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("hashids") }
            its(:version) { is_expected.to eq("1.1.4") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^1.1.4",
                  file: "package.json",
                  groups: ["dependencies"],
                  source: { type: "registry", url: "https://registry.npmjs.org" }
                }]
              )
            end
          end
        end

        context "with only dev dependencies" do
          let(:npm_fallback_version_above_v6_enabled) { false }

          let(:files) { project_dependency_files("npm6/only_dev_dependencies") }

          describe "the first dependency" do
            subject { top_level_dependencies.first }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("etag") }
            its(:version) { is_expected.to eq("1.8.1") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^1.0.0",
                  file: "package.json",
                  groups: ["devDependencies"],
                  source: { type: "registry", url: "https://registry.npmjs.org" }
                }]
              )
            end
          end
        end

        context "when the dependency is specified as both dev and runtime" do
          let(:files) { project_dependency_files("npm6/duplicate") }

          its(:length) { is_expected.to eq(1) }

          describe "the first dependency" do
            subject { top_level_dependencies.first }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("fetch-factory") }
            its(:version) { is_expected.to be_nil }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "0.1.x",
                  file: "package.json",
                  groups: ["dependencies"],
                  source: nil
                }, {
                  requirement: "^0.1.0",
                  file: "package.json",
                  groups: ["devDependencies"],
                  source: nil
                }]
              )
            end
          end
        end

        context "with a private-source dependency" do
          let(:files) { project_dependency_files("npm6/private_source") }

          its(:length) { is_expected.to eq(7) }

          describe "the first private dependency" do
            subject { top_level_dependencies[1] }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("chalk") }
            its(:version) { is_expected.to eq("2.3.0") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^2.0.0",
                  file: "package.json",
                  groups: ["dependencies"],
                  source: {
                    type: "registry",
                    url: "http://registry.npm.taobao.org"
                  }
                }]
              )
            end
          end

          describe "the gemfury dependency" do
            subject { top_level_dependencies[2] }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("@dependabot/etag") }
            its(:version) { is_expected.to eq("1.8.1") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^1.0.0",
                  file: "package.json",
                  groups: ["devDependencies"],
                  source: {
                    type: "registry",
                    url: "https://npm.fury.io/dependabot"
                  }
                }]
              )
            end
          end

          describe "the GPR dependency" do
            subject { top_level_dependencies[5] }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("@dependabot/pack-core-3") }
            its(:version) { is_expected.to eq("2.0.14") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^2.0.1",
                  file: "package.json",
                  groups: ["devDependencies"],
                  source: {
                    type: "registry",
                    url: "https://npm.pkg.github.com"
                  }
                }]
              )
            end

            context "with a credential that matches the hostname, but not the path" do
              let(:credentials) do
                [Dependabot::Credential.new(
                  {
                    "type" => "npm_registry",
                    "registry" => "npm.pkg.github.com/dependabot",
                    "username" => "x-access-token",
                    "password" => "token"
                  }
                )]
              end

              its(:requirements) do
                is_expected.to eq(
                  [{
                    requirement: "^2.0.1",
                    file: "package.json",
                    groups: ["devDependencies"],
                    source: {
                      type: "registry",
                      url: "https://npm.pkg.github.com"
                    }
                  }]
                )
              end
            end
          end

          describe "the scoped gitlab dependency" do
            subject { top_level_dependencies[6] }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("@dependabot/pack-core-4") }
            its(:version) { is_expected.to eq("2.0.14") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^2.0.1",
                  file: "package.json",
                  groups: ["devDependencies"],
                  source: {
                    type: "registry",
                    url: "https://gitlab.mydomain.com/api/v4/" \
                         "packages/npm"
                  }
                }]
              )
            end
          end

          describe "the scoped artifactory dependency" do
            subject { top_level_dependencies[3] }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("@dependabot/pack-core") }
            its(:version) { is_expected.to eq("2.0.14") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^2.0.1",
                  file: "package.json",
                  groups: ["devDependencies"],
                  source: {
                    type: "registry",
                    url: "https://artifactory01.mydomain.com/artifactory/api/" \
                         "npm/my-repo"
                  }
                }]
              )
            end
          end

          describe "the unscoped artifactory dependency" do
            subject { top_level_dependencies[0] }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("fetch-factory") }
            its(:version) { is_expected.to eq("0.0.1") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^0.0.1",
                  file: "package.json",
                  groups: ["dependencies"],
                  source: {
                    type: "registry",
                    url: "https://artifactory01.mydomain.com/artifactory/api/" \
                         "npm/my-repo"
                  }
                }]
              )
            end

            context "with credentials" do
              let(:credentials) do
                [Dependabot::Credential.new(
                  {
                    "type" => "npm_registry",
                    "registry" =>
                                       "artifactory01.mydomain.com.evil.com/artifactory/api/npm/my-repo",
                    "token" => "secret_token"
                  }
                ), Dependabot::Credential.new(
                  {
                    "type" => "npm_registry",
                    "registry" =>
                                      "artifactory01.mydomain.com/artifactory/api/npm/my-repo",
                    "token" => "secret_token"
                  }
                )]
              end

              its(:requirements) do
                is_expected.to eq(
                  [{
                    requirement: "^0.0.1",
                    file: "package.json",
                    groups: ["dependencies"],
                    source: {
                      type: "registry",
                      url: "https://artifactory01.mydomain.com/artifactory/" \
                           "api/npm/my-repo"
                    }
                  }]
                )
              end

              context "when excluding the auth token" do
                let(:credentials) do
                  [Dependabot::Credential.new(
                    {
                      "type" => "npm_registry",
                      "registry" =>
                                          "artifactory01.mydomain.com/artifactory/api/npm/my-repo"
                    }
                  )]
                end

                its(:requirements) do
                  is_expected.to eq(
                    [{
                      requirement: "^0.0.1",
                      file: "package.json",
                      groups: ["dependencies"],
                      source: {
                        type: "registry",
                        url: "https://artifactory01.mydomain.com/artifactory/" \
                             "api/npm/my-repo"
                      }
                    }]
                  )
                end
              end
            end
          end

          describe "the bintray dependency" do
            subject { top_level_dependencies[4] }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("@dependabot/pack-core-2") }
            its(:version) { is_expected.to eq("2.0.14") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^2.0.1",
                  file: "package.json",
                  groups: ["devDependencies"],
                  source: {
                    type: "registry",
                    url: "https://api.bintray.com/npm/dependabot/npm-private"
                  }
                }]
              )
            end
          end
        end

        context "with an optional dependency" do
          let(:files) { project_dependency_files("npm6/optional_dependencies") }

          its(:length) { is_expected.to eq(2) }

          describe "the last dependency" do
            subject { top_level_dependencies.last }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("etag") }
            its(:version) { is_expected.to eq("1.8.1") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^1.0.0",
                  file: "package.json",
                  groups: ["optionalDependencies"],
                  source: { type: "registry", url: "https://registry.npmjs.org" }
                }]
              )
            end
          end
        end

        context "with a path-based dependency" do
          let(:files) do
            project_dependency_files("npm6/path_dependency").tap do |files|
              file = files.find { |f| f.name == "deps/etag/package.json" }
              file.support_file = true
            end
          end

          it "doesn't include the path-based dependency" do
            expect(top_level_dependencies.length).to eq(3)
            expect(top_level_dependencies.map(&:name)).not_to include("etag")
          end
        end

        context "with a git-url dependency" do
          let(:npm_fallback_version_above_v6_enabled) { false }

          let(:files) { project_dependency_files("npm6/git_dependency") }

          its(:length) { is_expected.to eq(4) }

          describe "the git dependency" do
            subject { top_level_dependencies.last }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("is-number") }

            its(:version) do
              is_expected.to eq("af885e2e890b9ef0875edd2b117305119ee5bdc5")
            end

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: nil,
                  file: "package.json",
                  groups: ["devDependencies"],
                  source: {
                    type: "git",
                    url: "https://github.com/jonschlinkert/is-number.git",
                    branch: nil,
                    ref: nil
                  }
                }]
              )
            end

            context "when the lockfile has a branch for the version" do
              let(:npm_fallback_version_above_v6_enabled) { false }

              let(:files) { project_dependency_files("npm6/git_dependency_branch_version") }

              it "is excluded" do
                expect(top_level_dependencies.map(&:name))
                  .not_to include("is-number")
              end
            end
          end
        end

        context "with a github dependency" do
          let(:npm_fallback_version_above_v6_enabled) { false }

          let(:files) { project_dependency_files("npm6/github_dependency") }

          its(:length) { is_expected.to eq(1) }

          describe "the github dependency" do
            subject { top_level_dependencies.last }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("is-number") }

            its(:version) do
              is_expected.to eq("d5ac0584ee9ae7bd9288220a39780f155b9ad4c8")
            end

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: nil,
                  file: "package.json",
                  groups: ["devDependencies"],
                  source: {
                    type: "git",
                    url: "https://github.com/jonschlinkert/is-number",
                    branch: nil,
                    ref: "2.0.0"
                  }
                }]
              )
            end
          end

          context "when specifying a semver requirement" do
            let(:npm_fallback_version_above_v6_enabled) { false }

            let(:files) { project_dependency_files("npm6/github_dependency_semver") }
            let(:git_pack_fixture_name) { "is-number" }

            before do
              git_url = "https://github.com/jonschlinkert/is-number.git"
              git_header = {
                "content-type" => "application/x-git-upload-pack-advertisement"
              }
              pack_url = git_url + "/info/refs?service=git-upload-pack"
              stub_request(:get, pack_url)
                .with(basic_auth: %w(x-access-token token))
                .to_return(
                  status: 200,
                  body: fixture("git", "upload_packs", git_pack_fixture_name),
                  headers: git_header
                )
            end

            its(:length) { is_expected.to eq(1) }

            describe "the github dependency" do
              subject { top_level_dependencies.last }

              it { is_expected.to be_a(Dependabot::Dependency) }
              its(:name) { is_expected.to eq("is-number") }
              its(:version) { is_expected.to eq("2.0.2") }

              its(:requirements) do
                is_expected.to eq(
                  [{
                    requirement: "^2.0.0",
                    file: "package.json",
                    groups: ["devDependencies"],
                    source: {
                      type: "git",
                      url: "https://github.com/jonschlinkert/is-number",
                      branch: nil,
                      ref: nil
                    }
                  }]
                )
              end

              context "when a tag can't be found" do
                let(:git_pack_fixture_name) { "manifesto" }

                its(:version) do
                  is_expected.to eq("63d5b26c793194bf7f341a7203e0e5568c753539")
                end
              end

              context "when the git repo can't be found" do
                before do
                  git_url = "https://github.com/jonschlinkert/is-number.git"
                  pack_url = git_url + "/info/refs?service=git-upload-pack"
                  stub_request(:get, pack_url)
                    .with(basic_auth: %w(x-access-token token))
                    .to_return(status: 404)
                end

                its(:version) do
                  is_expected.to eq("63d5b26c793194bf7f341a7203e0e5568c753539")
                end
              end
            end
          end

          context "when not specifying a reference" do
            let(:npm_fallback_version_above_v6_enabled) { false }

            let(:files) { project_dependency_files("npm6/github_dependency_no_ref") }

            its(:length) { is_expected.to eq(1) }

            describe "the github dependency" do
              subject { top_level_dependencies.last }

              it { is_expected.to be_a(Dependabot::Dependency) }
              its(:name) { is_expected.to eq("is-number") }

              its(:version) do
                is_expected.to eq("d5ac0584ee9ae7bd9288220a39780f155b9ad4c8")
              end

              its(:requirements) do
                is_expected.to eq(
                  [{
                    requirement: nil,
                    file: "package.json",
                    groups: ["devDependencies"],
                    source: {
                      type: "git",
                      url: "https://github.com/jonschlinkert/is-number",
                      branch: nil,
                      ref: nil
                    }
                  }]
                )
              end
            end
          end

          context "when specifying with its shortname" do
            let(:npm_fallback_version_above_v6_enabled) { false }

            let(:files) { project_dependency_files("npm6/github_shortname") }

            its(:length) { is_expected.to eq(1) }

            describe "the github dependency" do
              subject { top_level_dependencies.last }

              it { is_expected.to be_a(Dependabot::Dependency) }
              its(:name) { is_expected.to eq("is-number") }

              its(:version) do
                is_expected.to eq("0c6b15a88bc10cd47f67a09506399dfc9ddc075d")
              end

              its(:requirements) do
                is_expected.to eq(
                  [{
                    requirement: nil,
                    file: "package.json",
                    groups: ["devDependencies"],
                    source: {
                      type: "git",
                      url: "https://github.com/jonschlinkert/is-number",
                      branch: nil,
                      ref: nil
                    }
                  }]
                )
              end
            end
          end
        end

        context "with only a package.json" do
          let(:project_name) { "npm6/simple" }
          let(:files) { project_dependency_files(project_name).select { |f| f.name == "package.json" } }

          its(:length) { is_expected.to eq(2) }

          describe "the first dependency" do
            subject { top_level_dependencies.first }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("fetch-factory") }
            its(:version) { is_expected.to be_nil }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^0.0.1",
                  file: "package.json",
                  groups: ["dependencies"],
                  source: nil
                }]
              )
            end
          end

          context "with a git dependency" do
            let(:project_name) { "npm6/git_dependency" }

            its(:length) { is_expected.to eq(4) }

            describe "the git dependency" do
              subject { top_level_dependencies.last }

              it { is_expected.to be_a(Dependabot::Dependency) }
              its(:name) { is_expected.to eq("is-number") }
              its(:version) { is_expected.to be_nil }

              its(:requirements) do
                is_expected.to eq(
                  [{
                    requirement: nil,
                    file: "package.json",
                    groups: ["devDependencies"],
                    source: {
                      type: "git",
                      url: "https://github.com/jonschlinkert/is-number.git",
                      branch: nil,
                      ref: nil
                    }
                  }]
                )
              end
            end

            context "when the dependency also has a non-git source" do
              let(:project_name) { "npm6/multiple_sources" }

              it "excludes the dependency" do
                expect(dependencies.map(&:name)).to eq(["fetch-factory"])
              end
            end
          end

          context "when it does flat resolution" do
            let(:project_name) { "npm6/flat_resolution" }

            its(:length) { is_expected.to eq(0) }
          end
        end
      end

      context "with an npm-shrinkwrap.json" do
        let(:files) { project_dependency_files("npm4/shrinkwrap") }

        its(:length) { is_expected.to eq(2) }

        context "with a version specified" do
          describe "the first dependency" do
            subject { top_level_dependencies.first }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("fetch-factory") }
            its(:version) { is_expected.to eq("0.0.1") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^0.0.1",
                  file: "package.json",
                  groups: ["dependencies"],
                  source: { type: "registry", url: "https://registry.npmjs.org" }
                }]
              )
            end
          end
        end

        context "when it has relative resolved paths" do
          let(:files) { project_dependency_files("npm4/shrinkwrap_relative") }

          its(:length) { is_expected.to eq(2) }

          context "with a version specified" do
            describe "the first dependency" do
              subject { top_level_dependencies.first }

              it { is_expected.to be_a(Dependabot::Dependency) }
              its(:name) { is_expected.to eq("fetch-factory") }
              its(:version) { is_expected.to eq("0.0.1") }

              its(:requirements) do
                is_expected.to eq(
                  [{
                    requirement: "^0.0.1",
                    file: "package.json",
                    groups: ["dependencies"],
                    source: nil
                  }]
                )
              end
            end
          end
        end
      end

      context "with a yarn.lock" do
        let(:files) { project_dependency_files("yarn/simple") }

        its(:length) { is_expected.to eq(2) }

        context "with a version specified" do
          describe "the first dependency" do
            subject { top_level_dependencies.first }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("fetch-factory") }
            its(:version) { is_expected.to eq("0.0.1") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^0.0.1",
                  file: "package.json",
                  groups: ["dependencies"],
                  source: { type: "registry", url: "https://registry.yarnpkg.com" }
                }]
              )
            end
          end
        end

        context "when a dist-tag is specified" do
          let(:files) { project_dependency_files("yarn/dist_tag") }

          describe "the first dependency" do
            subject { top_level_dependencies.first }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("npm") }
            its(:version) { is_expected.to eq("5.8.0") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "next",
                  file: "package.json",
                  groups: ["dependencies"],
                  source: { type: "registry", url: "https://registry.yarnpkg.com" }
                }]
              )
            end
          end
        end

        context "with only dev dependencies" do
          let(:files) { project_dependency_files("yarn/only_dev_dependencies") }

          describe "the first dependency" do
            subject { top_level_dependencies.first }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("etag") }
            its(:version) { is_expected.to eq("1.8.0") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^1.0.0",
                  file: "package.json",
                  groups: ["devDependencies"],
                  source: { type: "registry", url: "https://registry.yarnpkg.com" }
                }]
              )
            end
          end
        end

        context "with an optional dependency" do
          let(:files) { project_dependency_files("yarn/optional_dependencies") }

          its(:length) { is_expected.to eq(2) }

          describe "the last dependency" do
            subject { top_level_dependencies.last }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("etag") }
            its(:version) { is_expected.to eq("1.7.0") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^1.0.0",
                  file: "package.json",
                  groups: ["optionalDependencies"],
                  source: { type: "registry", url: "https://registry.yarnpkg.com" }
                }]
              )
            end
          end
        end

        context "with a resolution" do
          let(:files) { project_dependency_files("yarn/resolutions") }

          its(:length) { is_expected.to eq(1) }

          describe "the first dependency" do
            subject(:dependency) { top_level_dependencies.first }

            # Resolutions affect sub-dependencies, *not* top-level dependencies.
            # The parsed version should therefore be 0.1.0, *not* 1.0.0.
            it "has the right details" do
              expect(dependency).to be_a(Dependabot::Dependency)
              expect(dependency.name).to eq("lodash")
              expect(dependency.version).to eq("0.1.0")
              expect(dependency.requirements).to eq(
                [{
                  requirement: "^0.1.0",
                  file: "package.json",
                  groups: ["dependencies"],
                  source: { type: "registry", url: "https://registry.yarnpkg.com" }
                }]
              )
            end
          end
        end

        context "when it specifies a semver requirement" do
          let(:files) { project_dependency_files("yarn/github_dependency_yarn_semver") }

          its(:length) { is_expected.to eq(1) }

          describe "the github dependency" do
            subject { top_level_dependencies.last }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("is-number") }
            its(:version) { is_expected.to eq("2.0.2") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^2.0.0",
                  file: "package.json",
                  groups: ["devDependencies"],
                  source: {
                    type: "git",
                    url: "https://github.com/jonschlinkert/is-number",
                    branch: nil,
                    ref: nil
                  }
                }]
              )
            end
          end

          context "with #semver:" do
            let(:files) { project_dependency_files("yarn/github_dependency_semver") }

            its(:length) { is_expected.to eq(1) }

            describe "the github dependency" do
              subject { top_level_dependencies.last }

              it { is_expected.to be_a(Dependabot::Dependency) }
              its(:name) { is_expected.to eq("is-number") }
              its(:version) { is_expected.to eq("2.0.2") }

              its(:requirements) do
                is_expected.to eq(
                  [{
                    requirement: "^2.0.0",
                    file: "package.json",
                    groups: ["devDependencies"],
                    source: {
                      type: "git",
                      url: "https://github.com/jonschlinkert/is-number",
                      branch: nil,
                      ref: nil
                    }
                  }]
                )
              end
            end
          end
        end

        context "with a private-source dependency" do
          let(:files) { project_dependency_files("yarn/private_source") }

          its(:length) { is_expected.to eq(7) }

          describe "the second dependency" do
            subject { top_level_dependencies[1] }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("chalk") }
            its(:version) { is_expected.to eq("2.3.0") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^2.0.0",
                  file: "package.json",
                  groups: ["dependencies"],
                  source: {
                    type: "registry",
                    url: "http://registry.npm.taobao.org"
                  }
                }]
              )
            end
          end

          describe "the third dependency" do
            subject { top_level_dependencies[2] }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("@dependabot/etag") }
            its(:version) { is_expected.to eq("1.8.0") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^1.0.0",
                  file: "package.json",
                  groups: ["devDependencies"],
                  source: {
                    type: "registry",
                    url: "https://npm.fury.io/dependabot"
                  }
                }]
              )
            end
          end
        end

        context "with a path-based dependency" do
          let(:files) do
            project_dependency_files("yarn/path_dependency").tap do |files|
              file = files.find { |f| f.name == "deps/etag/package.json" }
              file.support_file = true
            end
          end

          it "doesn't include the path-based dependency" do
            expect(top_level_dependencies.length).to eq(3)
            expect(top_level_dependencies.map(&:name)).not_to include("etag")
          end
        end

        context "with a submodule dependency" do
          let(:files) do
            project_dependency_files("yarn/submodule_dependency").tap do |files|
              file = files.find { |f| f.name == "yarn-workspace-git-submodule-example/package.json" }
              file.support_file = true
            end
          end

          it "doesn't include the submodule dependency" do
            expect(dependencies.map(&:name)).not_to include("pino-pretty")
          end
        end

        context "with a symlinked dependency" do
          let(:files) { project_dependency_files("yarn/symlinked_dependency") }

          it "doesn't include the link dependency" do
            expect(top_level_dependencies.length).to eq(3)
            expect(top_level_dependencies.map(&:name)).not_to include("etag")
          end
        end

        context "with an aliased dependency" do
          let(:files) { project_dependency_files("yarn/aliased_dependency") }

          it "doesn't include the aliased dependency" do
            expect(top_level_dependencies.length).to eq(1)
            expect(top_level_dependencies.map(&:name)).to eq(["etag"])
            expect(dependencies.map(&:name)).not_to include("my-fetch-factory")
          end
        end

        context "with an npm aliased dependency" do
          let(:files) { project_dependency_files("grapher/npm_with_alias") }

          it "doesn't include the aliased dependency" do
            expect(top_level_dependencies.map(&:name)).to include("etag")
            expect(top_level_dependencies.map(&:name)).not_to include("is-number")
            expect(top_level_dependencies.map(&:name)).not_to include("my-is-number")
          end
        end

        context "with a pnpm aliased dependency" do
          let(:files) { project_dependency_files("pnpm/aliased_dependency") }

          it "doesn't include the aliased dependency" do
            expect(top_level_dependencies.map(&:name)).to include("etag")
            expect(top_level_dependencies.map(&:name)).not_to include("fetch-factory")
            expect(top_level_dependencies.map(&:name)).not_to include("my-fetch-factory")
          end
        end

        context "with an aliased dependency name (only supported by yarn)" do
          let(:files) { project_dependency_files("yarn/aliased_dependency_name") }

          it "doesn't include the aliased dependency" do
            expect(top_level_dependencies.length).to eq(1)
            expect(top_level_dependencies.map(&:name)).to eq(["etag"])
            expect(dependencies.map(&:name)).not_to include("my-fetch-factory")
          end
        end

        context "with an aliased dependency and dealias_packages enabled" do
          let(:files) { project_dependency_files("yarn/aliased_dependency") }
          let(:parser) do
            described_class.new(
              dependency_files: files,
              source: source,
              credentials: credentials,
              options: { dealias_packages: true }
            )
          end

          it "includes the real aliased package (fetch-factory)" do
            expect(top_level_dependencies.map(&:name)).to include("fetch-factory")
            expect(top_level_dependencies.map(&:name)).to include("etag")
          end
        end

        context "with an aliased dependency name (yarn-style) and dealias_packages enabled" do
          let(:files) { project_dependency_files("yarn/aliased_dependency_name") }
          let(:parser) do
            described_class.new(
              dependency_files: files,
              source: source,
              credentials: credentials,
              options: { dealias_packages: true }
            )
          end

          it "includes the real aliased package (fetch-factory)" do
            expect(top_level_dependencies.map(&:name)).to include("fetch-factory")
            expect(top_level_dependencies.map(&:name)).to include("etag")
          end
        end

        context "with an npm aliased dependency and dealias_packages enabled" do
          let(:files) { project_dependency_files("grapher/npm_with_alias") }
          let(:parser) do
            described_class.new(
              dependency_files: files,
              source: source,
              credentials: credentials,
              options: { dealias_packages: true }
            )
          end

          it "includes the real aliased package (is-number)" do
            expect(top_level_dependencies.map(&:name)).to include("is-number")
            expect(top_level_dependencies.map(&:name)).to include("etag")
            expect(top_level_dependencies.map(&:name)).not_to include("my-is-number")
          end
        end

        context "with a pnpm aliased dependency and dealias_packages enabled" do
          let(:files) { project_dependency_files("pnpm/aliased_dependency") }
          let(:parser) do
            described_class.new(
              dependency_files: files,
              source: source,
              credentials: credentials,
              options: { dealias_packages: true }
            )
          end

          it "includes the real aliased package (fetch-factory)" do
            expect(top_level_dependencies.map(&:name)).to include("fetch-factory")
            expect(top_level_dependencies.map(&:name)).not_to include("my-fetch-factory")
          end
        end

        context "with an aliased dependency, dealias_packages enabled, and no lockfile" do
          let(:files) { project_dependency_files("npm8/aliased_dependency_no_lockfile") }
          let(:parser) do
            described_class.new(
              dependency_files: files,
              source: source,
              credentials: credentials,
              options: { dealias_packages: true }
            )
          end

          it "includes the real aliased package with the requirement as version" do
            dep = top_level_dependencies.find { |d| d.name == "is-number" }
            expect(dep).not_to be_nil
            expect(dep.version).to be_nil
            expect(dep.requirements.first[:requirement]).to eq("^7.0.0")
          end

          it "still includes non-aliased packages" do
            expect(top_level_dependencies.map(&:name)).to include("etag")
          end
        end

        context "with a git dependency" do
          let(:files) { project_dependency_files("npm6_and_yarn/git_dependency") }

          its(:length) { is_expected.to eq(4) }

          describe "the git dependency" do
            subject { top_level_dependencies.last }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("is-number") }

            its(:version) do
              is_expected.to eq("af885e2e890b9ef0875edd2b117305119ee5bdc5")
            end

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: nil,
                  file: "package.json",
                  groups: ["devDependencies"],
                  source: {
                    type: "git",
                    url: "https://github.com/jonschlinkert/is-number.git",
                    branch: nil,
                    ref: nil
                  }
                }]
              )
            end

            context "when the lockfile entry's requirement is outdated" do
              let(:files) { project_dependency_files("yarn/git_dependency_outdated_req") }

              it { is_expected.to be_a(Dependabot::Dependency) }
              its(:name) { is_expected.to eq("is-number") }

              its(:version) do
                is_expected.to eq("af885e2e890b9ef0875edd2b117305119ee5bdc5")
              end

              its(:requirements) do
                is_expected.to eq(
                  [{
                    requirement: nil,
                    file: "package.json",
                    groups: ["devDependencies"],
                    source: {
                      type: "git",
                      url: "https://github.com/jonschlinkert/is-number.git",
                      branch: nil,
                      ref: nil
                    }
                  }]
                )
              end
            end
          end

          context "with a github dependency" do
            let(:files) { project_dependency_files("yarn/github_dependency_slash") }

            its(:length) { is_expected.to eq(1) }

            describe "the github dependency" do
              subject { top_level_dependencies.last }

              it { is_expected.to be_a(Dependabot::Dependency) }
              its(:name) { is_expected.to eq("bull-arena") }

              its(:version) do
                is_expected.to eq("717ae633af6429206bdc57ce994ce7e45ac48a8e")
              end

              its(:requirements) do
                is_expected.to eq(
                  [{
                    requirement: nil,
                    file: "package.json",
                    groups: ["dependencies"],
                    source: {
                      type: "git",
                      url: "https://github.com/bee-queue/arena",
                      branch: nil,
                      ref: "717ae633af6429206bdc57ce994ce7e45ac48a8e"
                    }
                  }]
                )
              end
            end
          end

          context "with auth details" do
            let(:files) { project_dependency_files("yarn/git_dependency_with_auth") }

            describe "the git dependency" do
              subject { top_level_dependencies.last }

              it { is_expected.to be_a(Dependabot::Dependency) }
              its(:name) { is_expected.to eq("is-number") }

              its(:version) do
                is_expected.to eq("af885e2e890b9ef0875edd2b117305119ee5bdc5")
              end

              its(:requirements) do
                is_expected.to eq(
                  [{
                    requirement: nil,
                    file: "package.json",
                    groups: ["devDependencies"],
                    source: {
                      type: "git",
                      url: "https://username:password@github.com/" \
                           "jonschlinkert/is-number.git",
                      branch: nil,
                      ref: nil
                    }
                  }]
                )
              end
            end

            context "when specified with https and a colon (supported by npm)" do
              let(:files) { project_dependency_files("npm6/git_dependency_with_auth") }

              describe "the git dependency" do
                subject { top_level_dependencies.last }

                its(:requirements) do
                  is_expected.to eq(
                    [{
                      requirement: nil,
                      file: "package.json",
                      groups: ["devDependencies"],
                      source: {
                        type: "git",
                        url: "https://username:password@github.com/" \
                             "jonschlinkert/is-number.git",
                        branch: nil,
                        ref: nil
                      }
                    }]
                  )
                end
              end
            end
          end
        end

        context "with a git source that comes from a sub-dependency" do
          let(:files) { project_dependency_files("yarn/git_dependency_from_subdep") }

          describe "the chalk dependency" do
            subject { dependencies.find { |d| d.name == "chalk" } }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:version) { is_expected.to eq("2.4.1") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^2.0.0",
                  file: "package.json",
                  groups: ["dependencies"],
                  source: nil
                }]
              )
            end
          end
        end

        context "with workspaces" do
          let(:files) { project_dependency_files("yarn/workspaces") }

          its(:length) { is_expected.to eq(3) }

          describe "the etag dependency" do
            subject { top_level_dependencies.find { |d| d.name == "etag" } }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("etag") }
            its(:version) { is_expected.to eq("1.8.1") }

            its(:requirements) do
              is_expected.to contain_exactly(
                {
                  requirement: "^1.1.0",
                  file: "packages/package1/package.json",
                  groups: ["devDependencies"],
                  source: { type: "registry", url: "https://registry.yarnpkg.com" }
                },
                {
                  requirement: "^1.0.0",
                  file: "other_package/package.json",
                  groups: ["devDependencies"],
                  source: { type: "registry", url: "https://registry.yarnpkg.com" }
                }
              )
            end
          end

          describe "the duplicated dependency" do
            subject { top_level_dependencies.find { |d| d.name == "lodash" } }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("lodash") }
            its(:version) { is_expected.to eq("1.2.0") }

            its(:requirements) do
              is_expected.to contain_exactly(
                {
                  requirement: "1.2.0",
                  file: "package.json",
                  groups: ["dependencies"],
                  source: { type: "registry", url: "https://registry.yarnpkg.com" }
                },
                {
                  requirement: "^1.2.1",
                  file: "other_package/package.json",
                  groups: ["dependencies"],
                  source: { type: "registry", url: "https://registry.yarnpkg.com" }
                },
                {
                  requirement: "^1.2.1",
                  file: "packages/package1/package.json",
                  groups: ["dependencies"],
                  source: { type: "registry", url: "https://registry.yarnpkg.com" }
                }
              )
            end
          end
        end

        context "with lerna.json" do
          let(:files) { project_dependency_files("npm6_and_yarn/lerna") }

          its(:length) { is_expected.to eq(5) }

          it "parses the lerna dependency" do
            dependency = top_level_dependencies.find { |d| d.name == "lerna" }
            expect(dependency).to be_a(Dependabot::Dependency)
            expect(dependency.name).to eq("lerna")
            expect(dependency.version).to eq("3.6.0")
            expect(dependency.requirements).to contain_exactly(
              {
                requirement: "^3.6.0",
                file: "package.json",
                groups: ["devDependencies"],
                source: { type: "registry", url: "https://registry.npmjs.org" }
              }
            )
          end

          it "parses the etag dependency" do
            dependency = top_level_dependencies.find { |d| d.name == "etag" }
            expect(dependency).to be_a(Dependabot::Dependency)
            expect(dependency.name).to eq("etag")
            expect(dependency.version).to eq("1.8.0")
            expect(dependency.requirements).to contain_exactly(
              {
                requirement: "^1.1.0",
                file: "packages/package1/package.json",
                groups: ["devDependencies"],
                source: { type: "registry", url: "https://registry.npmjs.org" }
              },
              {
                requirement: "^1.0.0",
                file: "packages/other_package/package.json",
                groups: ["devDependencies"],
                source: { type: "registry", url: "https://registry.npmjs.org" }
              }
            )
          end
        end
      end

      describe "with a yarn Berry compatible lockfile" do
        let(:files) { project_dependency_files("yarn_berry/simple") }

        its(:length) { is_expected.to eq(2) }

        context "with a version specified" do
          describe "the first dependency" do
            subject { top_level_dependencies.first }

            it { is_expected.to be_a(Dependabot::Dependency) }
            its(:name) { is_expected.to eq("fetch-factory") }
            its(:version) { is_expected.to eq("0.0.1") }

            its(:requirements) do
              is_expected.to eq(
                [{
                  requirement: "^0.0.1",
                  file: "package.json",
                  groups: ["dependencies"],
                  source: nil # TODO: Determine yarn berry sources, for now assume everything is on npmjs.org
                }]
              )
            end
          end
        end
      end

      context "with workspaces" do
        let(:files) { project_dependency_files("yarn_berry/workspaces") }

        its(:length) { is_expected.to eq(3) }

        describe "the etag dependency" do
          subject { top_level_dependencies.find { |d| d.name == "etag" } }

          it { is_expected.to be_a(Dependabot::Dependency) }
          its(:name) { is_expected.to eq("etag") }
          its(:version) { is_expected.to eq("1.8.1") }

          its(:requirements) do
            is_expected.to contain_exactly(
              {
                requirement: "^1.1.0",
                file: "packages/package1/package.json",
                groups: ["devDependencies"],
                source: nil # TODO: { type: "registry", url: "https://registry.yarnpkg.com" }
              },
              {
                requirement: "^1.0.0",
                file: "other_package/package.json",
                groups: ["devDependencies"],
                source: nil # TODO: { type: "registry", url: "https://registry.yarnpkg.com" }
              }
            )
          end
        end

        describe "the duplicated dependency" do
          subject { top_level_dependencies.find { |d| d.name == "lodash" } }

          it { is_expected.to be_a(Dependabot::Dependency) }
          its(:name) { is_expected.to eq("lodash") }
          its(:version) { is_expected.to eq("1.2.0") }

          its(:requirements) do
            is_expected.to contain_exactly(
              {
                requirement: "1.2.0",
                file: "package.json",
                groups: ["dependencies"],
                source: nil # TODO: { type: "registry", url: "https://registry.yarnpkg.com" }
              },
              {
                requirement: "^1.2.1",
                file: "other_package/package.json",
                groups: ["dependencies"],
                source: nil # TODO: { type: "registry", url: "https://registry.yarnpkg.com" }
              },
              {
                requirement: "^1.2.1",
                file: "packages/package1/package.json",
                groups: ["dependencies"],
                source: nil # TODO: { type: "registry", url: "https://registry.yarnpkg.com" }
              }
            )
          end
        end
      end

      context "with pnpm catalog protocol" do
        let(:files) { project_dependency_files("pnpm/catalogs_all_examples") }

        its(:length) { is_expected.to eq(6) }

        it "parses the dependency" do
          expect(top_level_dependencies.map(&:name)).to eq(
            %w(
              react-icons
              prettier
              express
              is-even
              react
              react-dom
            )
          )
        end

        it "parses the dependency requirements" do
          expected_dependencies = [
            {
              name: "react-icons",
              version: "4.3.1",
              requirements: [
                { requirement: "4.3.1", file: "pnpm-workspace.yaml", groups: ["dependencies"], source: nil }
              ]
            },
            {
              name: "prettier",
              version: "3.3.0",
              requirements: [
                { requirement: "3.3.0", file: "pnpm-workspace.yaml", groups: ["dependencies"], source: nil }
              ]
            },
            {
              name: "express",
              version: "4.15.2",
              requirements: [
                { requirement: "4.15.2", file: "pnpm-workspace.yaml", groups: ["dependencies"], source: nil }
              ]
            },
            {
              name: "is-even",
              version: "0.1.2",
              requirements: [
                { requirement: "0.1.2", file: "pnpm-workspace.yaml", groups: ["dependencies"], source: nil }
              ]
            },
            {
              name: "react",
              version: "16.0.0",
              requirements: [
                { requirement: "^18.0.0", file: "pnpm-workspace.yaml", groups: ["dependencies"], source: nil },
                { requirement: "16.0.0", file: "pnpm-workspace.yaml", groups: ["dependencies"], source: nil }
              ]
            },
            {
              name: "react-dom",
              version: "18.0.0",
              requirements: [
                { requirement: "18.0.0", file: "pnpm-workspace.yaml", groups: ["dependencies"], source: nil },
                { requirement: "^16.2.0", file: "pnpm-workspace.yaml", groups: ["dependencies"], source: nil }
              ]
            }
          ]

          expected_dependencies.each_with_index do |expected, index|
            expect(dependencies[index].name).to eq(expected[:name])
            expect(dependencies[index].version).to eq(expected[:version])
            expect(dependencies[index].requirements).to eq(expected[:requirements])
          end
        end
      end

      context "when catalog dependency types are declared in workspace manifests" do
        let(:root_manifest) { Dependabot::DependencyFile.new(name: "package.json", content: "{}") }
        let(:development_manifest) do
          Dependabot::DependencyFile.new(
            name: "packages/app/package.json",
            content: {
              "devDependencies" => {
                "eslint" => "catalog:",
                "prettier" => "catalog:tooling",
                "shared" => "catalog:"
              }
            }.to_json
          )
        end
        let(:production_manifest) do
          Dependabot::DependencyFile.new(
            name: "packages/production/package.json",
            content: { "dependencies" => { "shared" => "catalog:" } }.to_json
          )
        end
        let(:workspace_file) do
          Dependabot::DependencyFile.new(
            name: "pnpm-workspace.yaml",
            content: <<~YAML
              catalog:
                eslint: 10.0.1
                shared: 1.0.0
                unused: 1.0.0
              catalogs:
                tooling:
                  prettier: 3.3.0
            YAML
          )
        end
        let(:files) do
          [
            root_manifest,
            development_manifest,
            production_manifest,
            workspace_file
          ]
        end

        it "classifies development-only and named catalog dependencies as development" do
          eslint = dependencies.find { |dep| dep.name == "eslint" }
          prettier = dependencies.find { |dep| dep.name == "prettier" }

          expect(eslint.requirements.first.groups).to eq(["devDependencies"])
          expect(eslint).not_to be_production
          expect(prettier.requirements.first.groups).to eq(["devDependencies"])
          expect(prettier).not_to be_production
        end

        it "promotes a development catalog use when a later manifest uses it in production" do
          dependency = dependencies.find { |dep| dep.name == "shared" }

          expect(dependency.requirements.first.groups).to eq(["dependencies"])
          expect(dependency).to be_production
        end

        it "defaults an unreferenced catalog entry to production" do
          dependency = dependencies.find { |dep| dep.name == "unused" }

          expect(dependency.requirements.first.groups).to eq(["dependencies"])
          expect(dependency).to be_production
        end

        it "keeps production classification when the production manifest is visited first" do
          parser = described_class.new(
            dependency_files: [root_manifest, production_manifest, development_manifest, workspace_file],
            source: source,
            credentials: credentials
          )
          dependency = parser.parse.find { |dep| dep.name == "shared" }

          expect(dependency.requirements.first.groups).to eq(["dependencies"])
          expect(dependency).to be_production
        end

        it "treats optionalDependencies as production when catalog also appears in devDependencies" do
          optional_manifest = Dependabot::DependencyFile.new(
            name: "packages/optional/package.json",
            content: { "optionalDependencies" => { "shared" => "catalog:" } }.to_json
          )
          parser = described_class.new(
            dependency_files: [root_manifest, development_manifest, optional_manifest, workspace_file],
            source: source,
            credentials: credentials
          )
          dependency = parser.parse.find { |dep| dep.name == "shared" }

          expect(dependency.requirements.first.groups).to eq(["optionalDependencies"])
          expect(dependency).to be_production
        end

        it "ignores production references in support manifests when classifying a catalog entry" do
          support_manifest = Dependabot::DependencyFile.new(
            name: "../support/package.json",
            content: { "dependencies" => { "shared" => "catalog:" } }.to_json,
            support_file: true
          )
          parser = described_class.new(
            dependency_files: [root_manifest, development_manifest, support_manifest, workspace_file],
            source: source,
            credentials: credentials
          )
          dependency = parser.parse.find { |dep| dep.name == "shared" }

          expect(dependency.requirements.first.groups).to eq(["devDependencies"])
          expect(dependency).not_to be_production
        end
      end

      context "when a pnpm catalog name is numeric" do
        let(:files) do
          [
            Dependabot::DependencyFile.new(
              name: "package.json",
              content: { "devDependencies" => { "pkg" => "catalog:2024" } }.to_json
            ),
            Dependabot::DependencyFile.new(
              name: "pnpm-workspace.yaml",
              content: "catalogs:\n  2024:\n    pkg: 1.0.0\n"
            )
          ]
        end

        it "matches the numeric YAML key to the catalog reference" do
          expect(dependencies.find { |dep| dep.name == "pkg" }.requirements.first.groups)
            .to eq(["devDependencies"])
        end
      end

      context "when pnpm catalog names resemble YAML boolean values" do
        let(:files) do
          [
            Dependabot::DependencyFile.new(
              name: "package.json",
              content: {
                "devDependencies" => {
                  "pkg-on" => "catalog:on",
                  "pkg-yes" => "catalog:yes",
                  "pkg-no" => "catalog:no",
                  "pkg-false" => "catalog:false",
                  "pkg-zero" => "catalog:01"
                }
              }.to_json
            ),
            Dependabot::DependencyFile.new(
              name: "pnpm-workspace.yaml",
              content: <<~YAML
                catalogs:
                  on:
                    pkg-on: 1.0.0
                  yes:
                    pkg-yes: 1.0.0
                  no:
                    pkg-no: 1.0.0
                  "false":
                    pkg-false: 1.0.0
                  01:
                    pkg-zero: 1.0.0
              YAML
            )
          ]
        end

        it "matches each original catalog name to its development reference" do
          expect(dependencies.map(&:name)).to contain_exactly("pkg-on", "pkg-yes", "pkg-no", "pkg-false", "pkg-zero")
          expect(dependencies).to all(have_attributes(production?: false))
        end
      end

      context "when a pnpm catalog is inherited through a YAML merge" do
        let(:files) do
          [
            Dependabot::DependencyFile.new(
              name: "package.json",
              content: { "devDependencies" => { "pkg" => "catalog:on" } }.to_json
            ),
            Dependabot::DependencyFile.new(
              name: "pnpm-workspace.yaml",
              content: <<~YAML
                catalog_definitions: &catalog_definitions
                  on:
                    pkg: 1.0.0
                catalogs:
                  <<: *catalog_definitions
              YAML
            )
          ]
        end

        it "preserves catalog names when resolving YAML aliases and merge keys" do
          dependency = dependencies.find { |dep| dep.name == "pkg" }

          expect(dependency.requirements.first.groups).to eq(["devDependencies"])
          expect(dependency).not_to be_production
        end

        it "preserves catalog names when catalogs directly aliases a mapping" do
          workspace_file = Dependabot::DependencyFile.new(
            name: "pnpm-workspace.yaml",
            content: <<~YAML
              catalog_definitions: &catalog_definitions
                on:
                  pkg: 1.0.0
              catalogs: *catalog_definitions
            YAML
          )
          parser = described_class.new(
            dependency_files: [files.first, workspace_file],
            source: source,
            credentials: credentials
          )
          dependency = parser.parse.find { |dep| dep.name == "pkg" }

          expect(dependency.requirements.first.groups).to eq(["devDependencies"])
          expect(dependency).not_to be_production
        end
      end

      context "when a catalogued dependency also resolves to an older transitive version" do
        subject(:globals) { top_level_dependencies.find { |dep| dep.name == "globals" } }

        let(:files) { project_dependency_files("pnpm/catalog_duplicate_versions") }

        # globals is catalogued at ^17.11.0 and resolves to 17.11.0, but @eslint/eslintrc
        # pins a second copy at 14.0.0. Reporting the transitive version here makes the
        # updater try to bump a dependency that is already current, which yields no file
        # change at all.
        it "reports the catalogued version, not the transitive one" do
          expect(globals.version).to eq("17.11.0")
        end

        it "keeps the catalog requirement" do
          expect(globals.requirements).to eq(
            [{ requirement: "^17.11.0", file: "pnpm-workspace.yaml", groups: ["devDependencies"], source: nil }]
          )
        end

        it "still sees both resolutions" do
          expect(globals.metadata[:all_versions].map(&:version)).to contain_exactly("14.0.0", "17.11.0")
        end
      end
    end

    describe "sub-dependencies" do
      subject(:subdependencies) { dependencies.reject(&:top_level?) }

      context "with a yarn.lock" do
        let(:files) { project_dependency_files("yarn/no_lockfile_change") }

        its(:length) { is_expected.to eq(389) }
      end

      context "with a pnpm-lock.yaml" do
        let(:files) { project_dependency_files("pnpm/no_lockfile_change") }

        its(:length) { is_expected.to eq(366) }
      end

      context "with a JSR dependency (short form)" do
        subject(:parsed_file) { parser.parse }

        let(:files) { project_dependency_files("pnpm/jsr_dependency") }

        it "parses the JSR dependency with a JSR registry source" do
          dep = parsed_file.find { |d| d.name == "@arendjr/text-clipper" }
          expect(dep).not_to be_nil
          expect(dep.requirements).to contain_exactly(
            {
              requirement: "jsr:^3.0.0",
              file: "package.json",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://npm.jsr.io" }
            }
          )
        end
      end

      context "with a JSR dependency (long form)" do
        subject(:parsed_file) { parser.parse }

        let(:files) { project_dependency_files("pnpm/jsr_dependency_long_form") }

        it "parses the JSR dependency with a JSR registry source" do
          dep = parsed_file.find { |d| d.name == "@arendjr/text-clipper" }
          expect(dep).not_to be_nil
          expect(dep.requirements).to contain_exactly(
            {
              requirement: "jsr:@arendjr/text-clipper@^3.0.0",
              file: "package.json",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://npm.jsr.io" }
            }
          )
        end
      end

      context "with a package-lock.json" do
        let(:files) { project_dependency_files("npm6/blank_requirement") }

        its(:length) { is_expected.to eq(22) }
      end
    end

    context "with duplicate dependencies" do
      subject(:parsed_file) { parser.parse }

      let(:files) { project_dependency_files("npm6_and_yarn/duplicate_dependency") }

      it "includes both registries" do
        expect(parsed_file.count).to be(1)
        expect(parsed_file[0].requirements).to contain_exactly(
          {
            requirement: "^10.5.12",
            file: "package.json",
            groups: ["dependencies"],
            source: { type: "registry", url: "https://registry.yarnpkg.com" }
          },
          {
            requirement: "10.5.12",
            file: "package.json",
            groups: ["devDependencies"],
            source: { type: "registry", url: "https://registry.yarnpkg.com" }
          }
        )
      end
    end

    context "with multiple versions of a dependency" do
      subject(:parsed_file) { parser.parse }

      let(:files) { project_dependency_files("npm8/transitive_dependency_multiple_versions") }

      it "stores all versions of the dependency in its metadata" do
        name = "kind-of"
        dependency = parsed_file.find { |dep| dep.name == name }

        expect(dependency.metadata[:all_versions]).to eq(
          [
            Dependabot::Dependency.new(
              name: name,
              version: "3.2.2",
              requirements: [{
                requirement: "^3.2.2",
                file: "package.json",
                groups: ["dependencies"],
                source: { type: "registry", url: "https://registry.npmjs.org" }
              }],
              package_manager: "npm_and_yarn"
            ),
            Dependabot::Dependency.new(
              name: name,
              version: "6.0.2",
              requirements: [],
              package_manager: "npm_and_yarn"
            )
          ]
        )
      end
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
