# typed: false
# frozen_string_literal: true

# Sorbet cannot resolve fixtures and matchers in class-scope generated examples.

require "spec_helper"
require "dependabot/source"
require "dependabot/dependency_file"
require "dependabot/bundler/file_parser"
require_common_spec "file_parsers/shared_examples_for_file_parsers"

RSpec.describe Dependabot::Bundler::FileParser do
  let(:reject_external_code) { false }
  let(:dependency_files) { bundler_project_dependency_files("version_specified_gemfile") }
  let(:source) do
    Dependabot::Source.new(
      provider: "github",
      repo: "dependabot-fixtures/bump",
      directory: "/"
    )
  end
  let(:parser) do
    described_class.new(
      dependency_files: dependency_files,
      source: source,
      reject_external_code: reject_external_code
    )
  end

  it_behaves_like "a dependency file parser"

  describe "helper-result boundaries" do
    let(:gemfile) { Dependabot::DependencyFile.new(name: "Gemfile", content: "gem \"business\", \"~> 1.4.0\"\n") }
    let(:dependency_files) { [gemfile] }
    let(:operation) { "parsed_gemfile" }
    let(:record) do
      {
        "name" => "business",
        "requirement" => "~> 1.4.0",
        "groups" => ["default"],
        "source" => nil,
        "type" => "runtime"
      }
    end
    let(:result) { [record] }

    before do
      allow(Dependabot::Bundler::NativeHelpers).to receive(:run_bundler_subprocess).and_call_original
      allow(Dependabot::Bundler::NativeHelpers).to receive(:run_bundler_subprocess)
        .with(hash_including(function: operation)).and_return(result)
    end

    it "uses typed Gemfile records without changing group representation" do
      expect(parser.parse.first.requirements).to eq(
        [{ requirement: "~> 1.4.0", file: "Gemfile", source: nil, groups: [:default] }]
      )
    end

    context "with the same dependency declared in two files" do
      let(:dependency_files) do
        [gemfile, Dependabot::DependencyFile.new(name: "other.rb", content: gemfile.content)]
      end
      let(:record) { super().merge("source" => { "type" => "rubygems", "url" => "https://gems.example/" }) }

      it "keeps each requirement's source independent" do
        requirements = parser.parse.first.requirements
        expect(requirements.length).to eq(2)

        requirements.first.source_hash[:url] = "https://other.example/"
        expect(requirements.last.source_string("url")).to eq("https://gems.example/")
      end
    end

    ["2.7.2", "4.0.20"].each do |version|
      context "with BUNDLED WITH #{version}" do
        let(:dependency_files) do
          [
            gemfile,
            Dependabot::DependencyFile.new(
              name: "Gemfile.lock",
              content: <<~LOCK
                GEM
                  remote: https://rubygems.org/
                  specs:
                    business (1.4.0)

                PLATFORMS
                  ruby

                DEPENDENCIES
                  business (~> 1.4.0)

                BUNDLED WITH
                   #{version}
              LOCK
            )
          ]
        end

        it "selects the matching helper while retaining the locked version" do
          expect(parser.parse.first.version).to eq("1.4.0")
          expect(Dependabot::Bundler::NativeHelpers).to have_received(:run_bundler_subprocess)
            .with(hash_including(function: "parsed_gemfile", bundler_version: version.split(".").first))
        end
      end
    end

    context "with a malformed entry that is not declared in the file" do
      let(:result) { [record, record.merge("name" => "undeclared", "groups" => [1])] }

      it "decodes the complete result before declaration filtering" do
        expect { parser.parse }.to raise_error(Dependabot::DependencyFileNotEvaluatable) do |error|
          expect(error.message).to include(operation, gemfile.path, "[1]", "groups")
        end
      end
    end

    context "when the helper raises an unrelated type error" do
      before do
        allow(Dependabot::Bundler::NativeHelpers).to receive(:run_bundler_subprocess)
          .with(hash_including(function: operation)).and_raise(TypeError, "helper execution failed")
      end

      it "does not classify the exception as malformed output" do
        expect { parser.parse }.to raise_error(TypeError, "helper execution failed")
      end
    end

    context "with gemspec results" do
      let(:operation) { "parsed_gemspec" }
      let(:dependency_files) do
        [
          Dependabot::DependencyFile.new(
            name: "example.gemspec",
            content: <<~GEMSPEC
              Gem::Specification.new do |spec|
                spec.name = "example"
                spec.version = "1.0.0"
                spec.add_dependency "business", "~> 1.4.0"
              end
            GEMSPEC
          )
        ]
      end
      let(:record) { super().merge("groups" => nil) }

      it "preserves runtime gemspec groups" do
        expect(parser.parse.first.requirements).to eq(
          [{ requirement: "~> 1.4.0", file: "example.gemspec", source: nil, groups: ["runtime"] }]
        )
      end

      context "with another string dependency type" do
        let(:record) { super().merge("type" => "other") }

        it "preserves the development-group fallback" do
          expect(parser.parse.first.requirements.first.groups).to eq(["development"])
        end
      end

      context "with a malformed undeclared entry" do
        let(:result) { [record, record.merge("name" => "undeclared", "requirement" => 1)] }

        it "reports the operation, file, and field before filtering" do
          expect { parser.parse }.to raise_error(Dependabot::DependencyFileNotEvaluatable) do |error|
            expect(error.message).to include(operation, "example.gemspec", "[1]", "requirement")
          end
        end
      end
    end
  end

  describe "parse" do
    subject(:dependencies) { parser.parse }

    context "when the gemspec reads its Ruby version from a YAML support file" do
      let(:dependency_files) do
        [
          Dependabot::DependencyFile.new(
            name: "example.gemspec",
            content: <<~GEMSPEC
              require "yaml"
              ruby_version = YAML.load_file(".standard.yml")["ruby_version"]
              Gem::Specification.new do |spec|
                spec.name = "example"
                spec.version = "1.0.0"
                spec.required_ruby_version = ">= \#{ruby_version}.0"
                spec.add_dependency "business", "~> 1.4"
              end
            GEMSPEC
          ),
          Dependabot::DependencyFile.new(name: ".standard.yml", content: "ruby_version: 2.6\n", support_file: true)
        ]
      end

      it "parses the gemspec" do
        expect(dependencies.map(&:name)).to include("business")
      end
    end

    context "with a version specified" do
      its(:length) { is_expected.to eq(2) }

      describe "the first dependency" do
        subject { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: "~> 1.4.0",
            file: "Gemfile",
            source: nil,
            groups: [:default]
          }]
        end

        it { is_expected.to be_a(Dependabot::Dependency) }
        its(:name) { is_expected.to eq("business") }
        its(:requirements) { is_expected.to eq(expected_requirements) }
        its(:version) { is_expected.to eq("1.4.0") }
      end

      context "when that is a pre-release with a dash" do
        let(:dependency_files) { bundler_project_dependency_files("prerelease_with_dash_gemfile") }

        its(:length) { is_expected.to eq(2) }

        describe "the first dependency" do
          subject { dependencies.first }

          let(:expected_requirements) do
            [{
              requirement: "~> 1.4.0-rc1",
              file: "Gemfile",
              source: nil,
              groups: [:default]
            }]
          end

          it { is_expected.to be_a(Dependabot::Dependency) }
          its(:name) { is_expected.to eq("business") }
          its(:requirements) { is_expected.to eq(expected_requirements) }
          its(:version) { is_expected.to eq("1.4.0") }
        end
      end
    end

    context "with no version specified" do
      describe "the first dependency" do
        subject { dependencies.first }

        let(:dependency_files) { bundler_project_dependency_files("version_not_specified") }

        let(:expected_requirements) do
          [{
            requirement: ">= 0",
            file: "Gemfile",
            source: nil,
            groups: [:default]
          }]
        end

        it { is_expected.to be_a(Dependabot::Dependency) }
        its(:name) { is_expected.to eq("business") }
        its(:version) { is_expected.to eq("1.4.0") }
        its(:requirements) { is_expected.to eq(expected_requirements) }
      end
    end

    context "with a version specified as between two constraints" do
      let(:dependency_files) { bundler_project_dependency_files("version_between_bounds_gemfile") }

      its(:length) { is_expected.to eq(2) }

      describe "the first dependency" do
        subject { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: "> 1.0.0, < 1.5.0",
            file: "Gemfile",
            source: nil,
            groups: [:default]
          }]
        end

        its(:requirements) { is_expected.to eq(expected_requirements) }
      end
    end

    context "with development dependencies" do
      let(:dependency_files) { bundler_project_dependency_files("development_dependencies") }

      its(:length) { is_expected.to eq(2) }

      describe "the last dependency" do
        subject { dependencies.last }

        let(:expected_requirements) do
          [{
            requirement: "~> 1.4.0",
            file: "Gemfile",
            source: nil,
            groups: %i(development test)
          }]
        end

        it { is_expected.to be_a(Dependabot::Dependency) }
        its(:name) { is_expected.to eq("business") }
        its(:version) { is_expected.to eq("1.4.0") }
        its(:requirements) { is_expected.to eq(expected_requirements) }
      end
    end

    context "when using gems.rb and gems.locked" do
      let(:dependency_files) { bundler_project_dependency_files("version_specified_gems_rb") }

      its(:length) { is_expected.to eq(2) }

      describe "the first dependency" do
        subject { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: "~> 1.4.0",
            file: "gems.rb",
            source: nil,
            groups: [:default]
          }]
        end

        it { is_expected.to be_a(Dependabot::Dependency) }
        its(:name) { is_expected.to eq("business") }
        its(:requirements) { is_expected.to eq(expected_requirements) }
        its(:version) { is_expected.to eq("1.4.0") }
      end
    end

    context "with a git dependency" do
      let(:dependency_files) { bundler_project_dependency_files("git_source") }

      its(:length) { is_expected.to eq(5) }

      describe "an untagged dependency" do
        subject { dependencies.find { |d| d.name == "uk_phone_numbers" } }

        let(:expected_requirements) do
          [{
            requirement: ">= 0",
            file: "Gemfile",
            source: {
              type: "git",
              url: "https://github.com/dependabot-fixtures/uk_phone_numbers",
              branch: nil,
              ref: nil
            },
            groups: [:default]
          }]
        end

        it { is_expected.to be_a(Dependabot::Dependency) }
        its(:requirements) { is_expected.to eq(expected_requirements) }

        its(:version) do
          is_expected.to eq("1530024bd6a68d36ac18e04836ce110e0d433c36")
        end
      end

      describe "a tagged dependency" do
        subject { dependencies.find { |d| d.name == "que" } }

        let(:expected_requirements) do
          [{
            requirement: ">= 0",
            file: "Gemfile",
            source: {
              type: "git",
              url: "git@github.com:dependabot-fixtures/que",
              branch: nil,
              ref: "v0.11.6"
            },
            groups: [:default]
          }]
        end

        it { is_expected.to be_a(Dependabot::Dependency) }
        its(:requirements) { is_expected.to eq(expected_requirements) }

        its(:version) do
          is_expected.to eq("997d1a6ee76a1f254fd72ce16acbc8d347fcaee3")
        end
      end

      describe "a github dependency" do
        subject { dependencies.find { |d| d.name == "business" } }

        let(:dependency_files) { bundler_project_dependency_files("github_source") }

        let(:expected_requirements) do
          [{
            requirement: ">= 0",
            file: "Gemfile",
            source: {
              type: "git",
              url: "https://github.com/dependabot-fixtures/business.git",
              branch: nil,
              ref: nil
            },
            groups: [:default]
          }]
        end

        it { is_expected.to be_a(Dependabot::Dependency) }
        its(:requirements) { is_expected.to eq(expected_requirements) }

        its(:version) do
          is_expected.to eq("d31e445215b5af70c1604715d97dd953e868380e")
        end
      end

      context "with a subdependency of a git source" do
        subject { dependencies.find { |d| d.name == "kaminari-actionview" } }

        let(:dependency_files) { bundler_project_dependency_files("git_source_undeclared") }

        let(:expected_requirements) do
          [{
            requirement: ">= 0",
            file: "Gemfile",
            source: {
              type: "git",
              url: "https://github.com/dependabot-fixtures/kaminari",
              branch: nil,
              ref: nil
            },
            groups: [:default]
          }]
        end

        it { is_expected.to be_a(Dependabot::Dependency) }
        its(:name) { is_expected.to eq("kaminari-actionview") }
        its(:requirements) { is_expected.to eq(expected_requirements) }
      end
    end

    context "when rejecting external code" do
      let(:reject_external_code) { true }

      context "with no git sources" do
        let(:dependency_files) { bundler_project_dependency_files("version_specified_gemfile") }

        it "does not raise exception" do
          expect { parser.parse }.not_to raise_error
        end
      end

      context "with a git source" do
        let(:dependency_files) { bundler_project_dependency_files("git_source") }

        it "raises exception" do
          expect { parser.parse }.to raise_error(::Dependabot::UnexpectedExternalCode)
        end
      end

      context "with a subdependency of a git source" do
        let(:dependency_files) { bundler_project_dependency_files("git_source_undeclared") }

        it "raises exception" do
          expect { parser.parse }.to raise_error(::Dependabot::UnexpectedExternalCode)
        end
      end
    end

    context "with a dependency that only appears in the lockfile" do
      let(:dependency_files) { bundler_project_dependency_files("subdependency") }

      its(:length) { is_expected.to eq(2) }

      it "is included" do
        expect(dependencies.map(&:name)).to include("i18n")
      end
    end

    context "with a dependency that doesn't appear in the lockfile" do
      let(:dependency_files) { bundler_project_dependency_files("platform_windows") }

      its(:length) { is_expected.to eq(1) }

      it "is not included" do
        expect(dependencies.map(&:name)).not_to include("statesman")
      end
    end

    context "with a path-based dependency" do
      let(:dependency_files) do
        bundler_project_dependency_files("path_source")
      end

      let(:expected_requirements) do
        [{
          requirement: ">= 0.9.0",
          file: "Gemfile",
          source: { type: "path" },
          groups: [:default]
        }]
      end

      its(:length) { is_expected.to eq(15) }

      it "does not include the path dependency" do
        expect(dependencies.map(&:name)).not_to include("example")
      end

      it "includes the path dependency's sub-dependency" do
        sub_dep = dependencies.find { |dep| dep.name == "i18n" }
        expect(sub_dep.requirements).to eq([])
        expect(sub_dep.top_level?).to be(false)
      end

      context "when that comes from a .specification file" do
        let(:dependency_files) { bundler_project_dependency_files("version_specified_gemfile_specification") }

        it "includes the path dependency" do
          expect(dependencies.map(&:name)).not_to include("example")
        end
      end
    end

    context "with a gem from a private gem source" do
      let(:dependency_files) { bundler_project_dependency_files("specified_source") }

      its(:length) { is_expected.to eq(2) }

      describe "the private dependency" do
        subject { dependencies.last }

        let(:expected_requirements) do
          [{
            requirement: ">= 0",
            file: "Gemfile",
            source: {
              type: "rubygems",
              url: "https://SECRET_CODES@repo.fury.io/greysteil/"
            },
            groups: [:default]
          }]
        end

        it { is_expected.to be_a(Dependabot::Dependency) }
        its(:name) { is_expected.to eq("business") }
        its(:requirements) { is_expected.to eq(expected_requirements) }
      end
    end

    context "with a gem from a plugin gem source" do
      let(:dependency_files) { bundler_project_dependency_files("specified_plugin_source") }

      it "raises a helpful error" do
        expect { parser.parse }
          .to raise_error do |error|
          expect(error.class).to eq(Dependabot::DependencyFileNotEvaluatable)
          expect(error.message)
            .to include("No plugin sources available for aws-s3")
        end
      end
    end

    context "with a gem from the default source, specified as a block" do
      let(:dependency_files) { bundler_project_dependency_files("block_source_rubygems") }

      its(:length) { is_expected.to eq(2) }

      describe "the first dependency" do
        subject { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: ">= 0",
            file: "Gemfile",
            source: nil,
            groups: [:default]
          }]
        end

        it { is_expected.to be_a(Dependabot::Dependency) }
        its(:name) { is_expected.to eq("statesman") }
        its(:requirements) { is_expected.to eq(expected_requirements) }
      end
    end

    context "when the Gemfile can't be evaluated" do
      let(:dependency_files) { bundler_project_dependency_files("unevaluatable_japanese_gemfile") }

      it "raises a helpful error" do
        expect { parser.parse }
          .to raise_error do |error|
          expect(error.class).to eq(Dependabot::DependencyFileNotEvaluatable)
          expect(error.message.encoding.to_s).to eq("UTF-8")
        end
      end

      context "when it contains an exec command" do
        let(:dependency_files) { bundler_project_dependency_files("exec_error_gemfile") }

        it "raises a helpful error" do
          expect { parser.parse }
            .to raise_error do |error|
            expect(error.message)
              .to start_with("Error evaluating your dependency files")
            expect(error.class)
              .to eq(Dependabot::DependencyFileNotEvaluatable)
          end
        end
      end
    end

    context "with a Gemfile that uses eval_gemfile" do
      let(:dependency_files) { bundler_project_dependency_files("eval_gemfile_gemfile") }

      its(:length) { is_expected.to eq(2) }
    end

    context "with a Gemfile that includes a require" do
      let(:dependency_files) { bundler_project_dependency_files("includes_requires_gemfile") }

      it "blows up with a useful error" do
        expect { parser.parse }
          .to raise_error(Dependabot::DependencyFileNotEvaluatable)
      end
    end

    context "with a Gemfile that includes a file with require_relative" do
      let(:dependency_files) do
        bundler_project_dependency_files("includes_require_relative_gemfile").map do |file|
          path = Pathname.new(file.name)
          file.name = File.basename(path)
          dir = File.dirname(path)
          file.directory = dir
          file.name = "../#{file.name}" if dir != "nested"
          file
        end
      end

      its(:length) { is_expected.to eq(2) }
    end

    context "with a Gemfile that imports a gemspec" do
      let(:dependency_files) { bundler_project_dependency_files("imports_gemspec") }

      it "doesn't include the gemspec dependency (i.e., itself)" do
        expect(dependencies.map(&:name)).to match_array(%w(business statesman))
      end

      context "with a gemspec from a specific path" do
        let(:dependency_files) { bundler_project_dependency_files("imports_gemspec_from_path") }

        it "fetches details from the gemspec" do
          expect(dependencies.map(&:name))
            .to match_array(%w(business statesman))
          expect(dependencies.first.name).to eq("business")
          expect(dependencies.first.requirements)
            .to contain_exactly(
              {
                file: "Gemfile",
                requirement: "~> 1.4.0",
                groups: [:default],
                source: nil
              },
              {
                file: "subdir/example.gemspec",
                requirement: "~> 1.0",
                groups: ["runtime"],
                source: nil
              }
            )
        end

        context "with a gemspec with a float version number" do
          let(:dependency_files) { bundler_project_dependency_files("imports_gemspec_version_as_float") }

          it "includes the gemspec dependency" do
            expect(dependencies.map(&:name))
              .to match_array(%w(business statesman))
          end
        end
      end

      context "with two gemspecs" do
        let(:dependency_files) { bundler_project_dependency_files("imports_two_gemspecs") }

        it "fetches details from both gemspecs" do
          expect(dependencies.map(&:name))
            .to match_array(%w(business statesman))
          expect(dependencies.map(&:requirements))
            .to contain_exactly(
              [{
                requirement: "~> 1.0",
                groups: ["runtime"],
                source: nil,
                file: "example.gemspec"
              }],
              [{
                requirement: "~> 1.0",
                groups: ["runtime"],
                source: nil,
                file: "example2.gemspec"
              }]
            )
        end
      end

      context "with a large gemspec" do
        let(:dependency_files) { bundler_project_dependency_files("imports_gemspec_imports_gemspec_large") }

        it "includes details of each declaration" do
          expect(dependencies.count(&:top_level?)).to eq(13)
        end

        it "includes details of each sub-dependency" do
          expect(dependencies.count { |dep| !dep.top_level? }).to eq(23)

          diff_lcs = dependencies.find { |d| d.name == "diff-lcs" }
          expect(diff_lcs.subdependency_metadata).to eq([{ production: false }])

          addressable = dependencies.find { |d| d.name == "addressable" }
          expect(addressable.subdependency_metadata)
            .to eq([{ production: true }])
        end

        describe "a runtime gemspec dependency" do
          subject { dependencies.find { |dep| dep.name == "gitlab" } }

          let(:expected_requirements) do
            [{
              requirement: "~> 4.1",
              file: "example.gemspec",
              source: nil,
              groups: ["runtime"]
            }]
          end

          it { is_expected.to be_a(Dependabot::Dependency) }
          its(:name) { is_expected.to eq("gitlab") }
          its(:version) { is_expected.to eq("4.2.0") }
          its(:requirements) { is_expected.to eq(expected_requirements) }
        end

        describe "a development gemspec dependency" do
          subject { dependencies.find { |dep| dep.name == "webmock" } }

          let(:expected_requirements) do
            [{
              requirement: "~> 2.3.1",
              file: "example.gemspec",
              source: nil,
              groups: ["development"]
            }]
          end

          it { is_expected.to be_a(Dependabot::Dependency) }
          its(:name) { is_expected.to eq("webmock") }
          its(:version) { is_expected.to eq("2.3.2") }
          its(:requirements) { is_expected.to eq(expected_requirements) }
        end

        context "when that needs to be sanitized" do
          let(:dependency_files) { bundler_project_dependency_files("imports_gemspec_with_require") }

          it "includes details of each declaration" do
            expect(dependencies.count(&:top_level?)).to eq(13)
          end
        end

        context "when that can't be evaluated" do
          let(:dependency_files) { bundler_project_dependency_files("imports_gemspec_unevaluatable") }

          it "raises a helpful error" do
            expect { parser.parse }
              .to raise_error(Dependabot::DependencyFileNotEvaluatable)
          end
        end
      end
    end

    context "with a gemspec that loads dependencies from another gemspec dynamically" do
      let(:dependency_files) { bundler_project_dependency_files("gemspec_loads_another") }

      describe "a development dependency loaded from an external gemspec" do
        subject(:dependency) { dependencies.find { |d| d.name == "rake" } }

        it "is only loaded with its own gemspec as requirement" do
          expect(dependency.name).to eq("rake")
          expect(dependency.requirements.size).to eq(1)
          expect(dependency.requirements.first[:file]).to eq("another.gemspec")
        end
      end
    end

    context "with a gemspec and Gemfile (no lockfile)" do
      let(:dependency_files) { bundler_project_dependency_files("imports_gemspec_no_lockfile") }

      its(:length) { is_expected.to eq(13) }

      context "when a dependency appears in both" do
        let(:dependency_files) { bundler_project_dependency_files("imports_gemspec_git_override_no_lockfile") }

        its(:length) { is_expected.to eq(1) }

        describe "the first dependency" do
          subject { dependencies.first }

          let(:expected_requirements) do
            [
              {
                requirement: "~> 1.0",
                file: "example.gemspec",
                source: nil,
                groups: ["runtime"]
              },
              {
                requirement: "~> 1.4.0",
                file: "Gemfile",
                source: {
                  type: "git",
                  url: "https://github.com/dependabot-fixtures/business",
                  branch: nil,
                  ref: nil
                },
                groups: [:default]
              }
            ]
          end

          it { is_expected.to be_a(Dependabot::Dependency) }
          its(:name) { is_expected.to eq("business") }
          its(:version) { is_expected.to be_nil }

          its(:requirements) do
            is_expected.to match_array(expected_requirements)
          end
        end
      end
    end

    context "with only a gemspec" do
      let(:dependency_files) { bundler_project_dependency_files("gemspec_no_lockfile") }

      its(:length) { is_expected.to eq(11) }

      describe "the last dependency" do
        subject { dependencies.last }

        let(:expected_requirements) do
          [{
            requirement: ">= 0",
            file: "example.gemspec",
            source: nil,
            groups: ["development"]
          }]
        end

        it { is_expected.to be_a(Dependabot::Dependency) }
        its(:name) { is_expected.to eq("rake") }
        its(:version) { is_expected.to be_nil }
        its(:requirements) { is_expected.to eq(expected_requirements) }
      end

      context "when that needs to be sanitized" do
        let(:dependency_files) { bundler_project_dependency_files("gemspec_with_require_no_lockfile") }

        its(:length) { is_expected.to eq(11) }
      end
    end

    context "with only a gemfile" do
      let(:dependency_files) { bundler_project_dependency_files("version_specified_no_lockfile") }

      its(:length) { is_expected.to eq(2) }

      describe "the first dependency" do
        subject { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: "~> 1.4.0",
            file: "Gemfile",
            source: nil,
            groups: [:default]
          }]
        end

        it { is_expected.to be_a(Dependabot::Dependency) }
        its(:name) { is_expected.to eq("business") }
        its(:version) { is_expected.to be_nil }
        its(:requirements) { is_expected.to eq(expected_requirements) }
      end

      context "with a dependency for an alternative platform" do
        let(:dependency_files) { bundler_project_dependency_files("platform_windows_no_lockfile") }

        its(:length) { is_expected.to eq(1) }

        it "is not included" do
          expect(dependencies.map(&:name)).not_to include("statesman")
        end
      end
    end
  end

  describe "#package_manager" do
    context "when there are no constraints" do
      it "returns the correct package manager with no requirement" do
        expect(parser.ecosystem.package_manager).to be_a(Dependabot::Bundler::PackageManager)
        expect(parser.ecosystem.package_manager.requirement).to be_nil
      end
    end

    context "when there are constraints" do
      context "when bundler requirement specified in the Gemfile" do
        let(:dependency_files) { bundler_project_dependency_files("bundler_specified") }

        it "returns the correct package manager with requirement" do
          expect(parser.ecosystem.package_manager).to be_a(Dependabot::Bundler::PackageManager)
          expect(parser.ecosystem.package_manager.requirement).to be_a(Dependabot::Bundler::Requirement)
          expect(parser.ecosystem.package_manager.requirement.min_version).to eq(Dependabot::Version.new("2.3.0"))
          expect(parser.ecosystem.package_manager.requirement.max_version).to eq(Dependabot::Version.new("2.4.0"))
        end
      end

      context "when bundler requirement specified in .gemspec" do
        let(:dependency_files) { bundler_project_dependency_files("gemfile_example") }

        it "returns the correct package manager with requirement" do
          expect(parser.ecosystem.package_manager).to be_a(Dependabot::Bundler::PackageManager)
          expect(parser.ecosystem.package_manager.requirement).to be_a(Dependabot::Bundler::Requirement)
          expect(parser.ecosystem.package_manager.requirement.min_version).to eq(Dependabot::Version.new("1.12.0"))
          expect(parser.ecosystem.package_manager.requirement.max_version).to be_nil
        end
      end
    end
  end
end
