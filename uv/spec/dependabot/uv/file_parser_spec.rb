# typed: false
# Sorbet cannot resolve generated parser examples. https://srb.help/7003
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency_file"
require "dependabot/source"
require "dependabot/uv/file_parser"
require_common_spec "file_parsers/shared_examples_for_file_parsers"

RSpec.describe Dependabot::Uv::FileParser do
  let(:requirements_fixture_name) { "version_specified.txt" }
  let(:requirements_body) { fixture("requirements", requirements_fixture_name) }
  let(:requirements) do
    Dependabot::DependencyFile.new(
      name: "requirements.txt",
      content: requirements_body
    )
  end
  let(:files) { [requirements] }
  let(:reject_external_code) { false }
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
      reject_external_code: reject_external_code
    )
  end

  it_behaves_like "a dependency file parser"

  describe "parse" do
    subject(:dependencies) { parser.parse }

    its(:length) { is_expected.to eq(5) }

    context "with requirements helper results" do
      let(:requirements_body) { "requests[security]==2.31.0\n" }
      let(:helper_record) do
        {
          "name" => "requests",
          "version" => "2.31.0",
          "markers" => "None",
          "file" => "requirements.txt",
          "requirement" => "==2.31.0",
          "extras" => ["security"]
        }
      end
      let(:helper_result) { [helper_record] }

      before do
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess).and_call_original
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
          .with(hash_including(function: "parse_requirements")).and_return(helper_result)
        allow(parser).to receive(:python_raw_version).and_return("3.13.1")
      end

      it "preserves UV's extras in the dependency name" do
        expect(dependencies.first).to have_attributes(
          name: "requests[security]",
          version: "2.31.0",
          package_manager: "uv"
        )
        expect(dependencies.first.requirements).to eq(
          [{
            requirement: "==2.31.0",
            file: "requirements.txt",
            groups: ["dependencies"],
            source: nil
          }]
        )
      end

      [nil, "None"].each do |marker|
        context "with #{marker.inspect} as the marker" do
          let(:helper_record) { super().merge("markers" => marker, "version" => nil, "requirement" => "<3") }

          it "does not filter an unmarked requirement" do
            expect(dependencies.map(&:name)).to eq(["requests[security]"])
          end
        end
      end

      context "without a marker field" do
        let(:helper_record) { super().except("markers") }

        it "treats the requirement as unmarked" do
          expect(dependencies.map(&:name)).to eq(["requests[security]"])
        end
      end

      context "with an empty marker and an upper-bound requirement" do
        let(:helper_record) { super().merge("markers" => "", "requirement" => "<3") }

        it "preserves the existing upper-bound filtering" do
          expect(dependencies).to be_empty
        end
      end

      context "with a missing helper result" do
        let(:helper_result) { nil }

        it "reports a malformed requirements result" do
          expect { dependencies }.to raise_error(
            Dependabot::DependencyFileNotEvaluatable,
            "parse_requirements result must be an array"
          )
        end
      end

      context "with a malformed record excluded by its marker" do
        let(:helper_result) do
          [
            helper_record,
            helper_record.merge("name" => "ignored", "markers" => "python_version < \"3.0\"", "extras" => [1])
          ]
        end

        it "rejects the complete result before filtering records" do
          expect { dependencies }.to raise_error(
            Dependabot::DependencyFileNotEvaluatable,
            /parse_requirements result\[1\].*extras/
          )
        end
      end

      context "with invalid requirement syntax" do
        let(:helper_record) { super().merge("requirement" => "not a requirement") }

        it "preserves the requirement evaluation error" do
          expect { dependencies }.to raise_error(Dependabot::DependencyFileNotEvaluatable)
        end
      end

      [
        ["InstallationError: invalid input", Dependabot::DependencyFileNotEvaluatable],
        ["Unexpected helper failure", Dependabot::SharedHelpers::HelperSubprocessFailed]
      ].each do |message, error_class|
        context "when the helper reports #{message}" do
          let(:helper_error) do
            Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: message, error_context: {})
          end

          before do
            allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
              .with(hash_including(function: "parse_requirements")).and_raise(helper_error)
          end

          it "preserves the existing helper error mapping" do
            expect { dependencies }.to raise_error(error_class, message)
          end
        end
      end

      context "when the helper call itself raises a type error" do
        before do
          allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
            .with(hash_including(function: "parse_requirements")).and_raise(TypeError, "unexpected helper type error")
        end

        it "does not treat it as a malformed result" do
          expect { dependencies }.to raise_error(TypeError, "unexpected helper type error")
        end
      end
    end

    context "with a version specified" do
      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("psycopg2")
          expect(dependency.version).to eq("2.6.1")
          expect(dependency.requirements).to eq(
            [{
              requirement: "==2.6.1",
              file: "requirements.txt",
              groups: ["dependencies"],
              source: nil
            }]
          )
        end
      end
    end

    context "with a .python-version file" do
      let(:files) { [requirements, python_version_file] }
      let(:python_version_file) do
        Dependabot::DependencyFile.new(
          name: ".python-version",
          content: "2.7.18\n"
        )
      end

      its(:length) { is_expected.to eq(5) }
    end

    context "with jinja templates" do
      let(:requirements_fixture_name) { "jinja_requirements.txt" }

      it "raises a Dependabot::DependencyFileNotEvaluatable error" do
        expect { parser.parse }
          .to raise_error(Dependabot::DependencyFileNotEvaluatable)
      end
    end

    context "with comments" do
      let(:requirements_fixture_name) { "comments.txt" }

      its(:length) { is_expected.to eq(2) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("psycopg2")
          expect(dependency.version).to eq("2.6.1")
          expect(dependency.requirements).to eq(
            [{
              requirement: "==2.6.1",
              file: "requirements.txt",
              groups: ["dependencies"],
              source: nil
            }]
          )
        end
      end
    end

    context "with markers" do
      context "when the marker <= 2.6" do
        before do
          allow(parser).to receive(:python_raw_version).and_return("2.6")
        end

        let(:requirements_fixture_name) { "markers.txt" }

        it "then the dependency version should be 1.0.4" do
          expect(dependencies.length).to eq(1)

          dependency = dependencies.first

          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("distro")
          expect(dependency.version).to eq("1.0.4")
          expect(dependency.requirements).to eq(
            [{
              requirement: "==1.0.4",
              file: "requirements.txt",
              groups: ["dependencies"],
              source: nil
            }]
          )
        end
      end

      context "when the marker => 2.7" do
        before do
          allow(parser).to receive(:python_raw_version).and_return("2.7")
        end

        let(:requirements_fixture_name) { "markers.txt" }

        it "then the dependency version should be 1.3.0" do
          expect(dependencies.length).to eq(1)

          dependency = dependencies.first

          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("distro")
          expect(dependency.version).to eq("1.3.0")
          expect(dependency.requirements).to eq(
            [{
              requirement: "==1.3.0",
              file: "requirements.txt",
              groups: ["dependencies"],
              source: nil
            }]
          )
        end
      end

      context "when there is a combination of multiple conditions with 'and' in a marker" do
        before do
          allow(parser).to receive(:python_raw_version).and_return("3.13.1")
        end

        # python_version >= '3.0' and python_version <= '3.7'
        let(:requirements_fixture_name) { "markers_with_combination_of_conditions.txt" }

        it "then the dependency version should be 1.3.0" do
          expect(dependencies.length).to eq(1)

          dependency = dependencies.first

          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("arrow")
          expect(dependency.version).to eq("1.3.0")
          expect(dependency.requirements).to eq(
            [{
              requirement: "==1.3.0",
              file: "requirements.txt",
              groups: ["dependencies"],
              source: nil
            }]
          )
        end
      end

      context "when including a < in the requirement" do
        let(:requirements_fixture_name) { "markers_2.txt" }

        it "parses only the >= marker" do
          expect(dependencies.length).to eq(1)

          dependency = dependencies.first

          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("cryptography")
          expect(dependency.version).to eq("2.7")
          expect(dependency.requirements).to eq(
            [{
              requirement: "==2.7",
              file: "requirements.txt",
              groups: ["dependencies"],
              source: nil
            }]
          )
        end
      end

      context "when the marker is malformed" do
        before do
          allow(parser).to receive(:python_raw_version).and_return("3.13.3")
        end

        let(:requirements_fixture_name) { "malformed_markers.txt" }

        # An unparseable python_version clause can't be evaluated, so it's treated as
        # satisfied rather than silently dropping the dependency.
        it "keeps the dependency" do
          expect(dependencies.length).to eq(1)

          dependency = dependencies.first

          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("arrow")
          expect(dependency.version).to eq("1.3.0")
          expect(dependency.requirements).to eq(
            [{
              requirement: "==1.3.0",
              file: "requirements.txt",
              groups: ["dependencies"],
              source: nil
            }]
          )
        end
      end

      context "when the marker combines python_version with other environment markers" do
        let(:requirements_body) { "arrow==1.3.0 ; #{marker}\n" }

        before do
          allow(parser).to receive(:python_raw_version).and_return(python_version)
        end

        context "when a satisfied python_version is joined to a non-numeric marker using 'and'" do
          let(:marker) { 'python_version >= "3.9" and platform_machine == "x86_64"' }
          let(:python_version) { "3.11" }

          it "keeps the dependency" do
            expect(dependencies.map(&:name)).to eq(["arrow"])
          end
        end

        context "when an unsatisfied python_version is joined to a non-numeric marker using 'and'" do
          let(:marker) { 'python_version >= "3.9" and platform_machine == "x86_64"' }
          let(:python_version) { "3.8" }

          it "discards the dependency" do
            expect(dependencies).to be_empty
          end
        end

        context "when a satisfied python_version is joined to a non-numeric marker using 'or'" do
          let(:marker) { 'python_version >= "3.9" or platform_machine == "x86_64"' }
          let(:python_version) { "3.11" }

          it "keeps the dependency" do
            expect(dependencies.map(&:name)).to eq(["arrow"])
          end
        end

        context "when an unsatisfied python_version is joined to a non-numeric marker using 'or'" do
          let(:marker) { 'python_version >= "3.9" or platform_machine == "x86_64"' }
          let(:python_version) { "3.8" }

          it "keeps the dependency, since the other marker is assumed satisfied" do
            expect(dependencies.map(&:name)).to eq(["arrow"])
          end
        end

        context "when an unsatisfied python_version is joined to another numeric marker using 'or'" do
          let(:marker) { 'python_version < "3.0" or implementation_version >= "3.0"' }
          let(:python_version) { "3.11" }

          it "keeps the dependency, since the other marker is assumed satisfied" do
            expect(dependencies.map(&:name)).to eq(["arrow"])
          end
        end

        context "with a satisfied python_full_version" do
          let(:marker) { 'python_full_version >= "3.9.0"' }
          let(:python_version) { "3.11.2" }

          it "keeps the dependency" do
            expect(dependencies.map(&:name)).to eq(["arrow"])
          end
        end

        context "with an unsatisfied python_full_version" do
          let(:marker) { 'python_full_version >= "3.9.0"' }
          let(:python_version) { "3.8.5" }

          it "discards the dependency" do
            expect(dependencies).to be_empty
          end
        end
      end
    end

    context "with extras" do
      let(:requirements_fixture_name) { "extras.txt" }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("psycopg2[bar,foo]")
          expect(dependency.version).to eq("2.6.1")
          expect(dependency.requirements).to eq(
            [{
              requirement: "==2.6.1",
              file: "requirements.txt",
              groups: ["dependencies"],
              source: nil
            }]
          )
        end
      end
    end

    context "with an 'unsafe' name" do
      let(:requirements_body) { "mypy_extensions==0.2.0" }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        it "normalises the name" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("mypy-extensions")
        end
      end
    end

    context "with invalid lines" do
      let(:requirements_fixture_name) { "invalid_lines.txt" }

      it "raises a Dependabot::DependencyFileNotEvaluatable error" do
        expect { parser.parse }
          .to raise_error(Dependabot::DependencyFileNotEvaluatable)
      end
    end

    context "with tarball path dependencies" do
      let(:files) { [pyproject, requirements, tarball_path_dependency] }
      let(:requirements) do
        Dependabot::DependencyFile.new(
          name: "requirements.txt",
          content: fixture("requirements", "tarball_path_dependency")
        )
      end
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: fixture("pyproject_files", "tarball_path_dependency.toml")
        )
      end
      let(:tarball_path_dependency) do
        Dependabot::DependencyFile.new(
          name: "taxtea-0.6.0.tar.gz",
          content: fixture("path_dependencies", "taxtea-0.6.0.tar.gz")
        )
      end

      describe "the tarball dependency requirement" do
        it "is not parsed" do
          expect(dependencies).to eq([])
        end
      end
    end

    context "when itself is required" do
      let(:files) { [requirements] }
      let(:requirements_fixture_name) { "cascading.txt" }
      let(:requirements) do
        Dependabot::DependencyFile.new(
          name: "more_requirements.txt",
          content: requirements_body
        )
      end

      it "raises a Dependabot::DependencyFileNotEvaluatable error" do
        expect { parser.parse }
          .to raise_error(Dependabot::DependencyFileNotEvaluatable)
      end
    end

    context "with an invalid value" do
      let(:requirements_fixture_name) { "invalid_value.txt" }

      it "raises a Dependabot::DependencyFileNotEvaluatable error" do
        expect { parser.parse }
          .to raise_error(Dependabot::DependencyFileNotEvaluatable)
      end
    end

    context "with invalid options" do
      let(:requirements_fixture_name) { "invalid_options.txt" }

      it "raises a Dependabot::DependencyFileNotEvaluatable error" do
        expect { parser.parse }
          .to raise_error(Dependabot::DependencyFileNotEvaluatable)
      end
    end

    context "with invalid requirements" do
      let(:requirements_fixture_name) { "invalid_requirements.txt" }

      it "raises a Dependabot::DependencyFileNotEvaluatable error" do
        expect { parser.parse }
          .to raise_error(Dependabot::DependencyFileNotEvaluatable)
      end
    end

    context "with remote constraints" do
      let(:requirements_fixture_name) { "remote_constraints.txt" }

      its(:length) { is_expected.to eq(0) }
    end

    context "with no version specified" do
      let(:requirements_fixture_name) { "version_not_specified.txt" }

      its(:length) { is_expected.to eq(2) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("psycopg2")
          expect(dependency.version).to be_nil
          expect(dependency.requirements.first[:requirement]).to be_nil
        end
      end
    end

    context "with prefix matching specified" do
      let(:requirements_fixture_name) { "prefix_match.txt" }

      its(:length) { is_expected.to eq(2) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("psycopg2")
          expect(dependency.version).to be_nil
          expect(dependency.requirements.first[:requirement]).to eq("==2.6.*")
        end
      end
    end

    context "with a version specified as between two constraints" do
      let(:requirements_fixture_name) { "version_between_bounds.txt" }

      its(:length) { is_expected.to eq(2) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("psycopg2")
          expect(dependency.version).to be_nil
          expect(dependency.requirements.first[:requirement])
            .to eq("<=3.0.0,==2.6.1")
        end
      end
    end

    context "with a git dependency" do
      let(:requirements_fixture_name) { "with_git_dependency.txt" }

      its(:length) { is_expected.to eq(2) }
    end

    context "with a file dependency" do
      let(:requirements_fixture_name) { "with_path_dependency.txt" }

      its(:length) { is_expected.to eq(1) }
    end

    context "with requirements-dev.txt" do
      let(:file) { [requirements] }
      let(:requirements) do
        Dependabot::DependencyFile.new(
          name: "requirements-dev.txt",
          content: fixture("requirements", "version_specified.txt")
        )
      end

      its(:length) { is_expected.to eq(5) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("psycopg2")
          expect(dependency.version).to eq("2.6.1")
          expect(dependency.requirements).to eq(
            [{
              requirement: "==2.6.1",
              file: "requirements-dev.txt",
              groups: ["dev-dependencies"],
              source: nil
            }]
          )
        end
      end
    end

    context "with dev-requirements.txt" do
      let(:file) { [requirements] }
      let(:requirements) do
        Dependabot::DependencyFile.new(
          name: "dev-requirements.txt",
          content: fixture("requirements", "version_specified.txt")
        )
      end

      its(:length) { is_expected.to eq(5) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("psycopg2")
          expect(dependency.version).to eq("2.6.1")
          expect(dependency.requirements).to eq(
            [{
              requirement: "==2.6.1",
              file: "dev-requirements.txt",
              groups: ["dev-dependencies"],
              source: nil
            }]
          )
        end
      end
    end

    context "with requirements/dev.txt" do
      let(:file) { [requirements] }
      let(:requirements) do
        Dependabot::DependencyFile.new(
          name: "requirements/dev.txt",
          content: fixture("requirements", "version_specified.txt")
        )
      end

      its(:length) { is_expected.to eq(5) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("psycopg2")
          expect(dependency.version).to eq("2.6.1")
          expect(dependency.requirements).to eq(
            [{
              requirement: "==2.6.1",
              file: "requirements/dev.txt",
              groups: ["dev-dependencies"],
              source: nil
            }]
          )
        end
      end
    end

    context "with child requirement files" do
      let(:files) { [requirements, child_requirements] }
      let(:requirements_fixture_name) { "cascading.txt" }
      let(:child_requirements) do
        Dependabot::DependencyFile.new(
          name: "more_requirements.txt",
          content: fixture("requirements", "version_specified.txt")
        )
      end

      its(:length) { is_expected.to eq(6) }

      it "has the right details" do
        expect(dependencies).to contain_exactly(
          Dependabot::Dependency.new(
            name: "requests",
            version: "2.4.1",
            requirements: [{
              requirement: "==2.4.1",
              file: "requirements.txt",
              groups: ["dependencies"],
              source: nil
            }],
            package_manager: "uv"
          ),
          Dependabot::Dependency.new(
            name: "attrs",
            version: "18.0.0",
            requirements: [{
              requirement: "==18.0.0",
              file: "more_requirements.txt",
              groups: ["dependencies"],
              source: nil
            }],
            package_manager: "uv"
          ),
          Dependabot::Dependency.new(
            name: "aiocache[redis]",
            version: "0.10.0",
            requirements: [{
              requirement: "==0.10.0",
              file: "more_requirements.txt",
              groups: ["dependencies"],
              source: nil
            }],
            package_manager: "uv"
          ),
          Dependabot::Dependency.new(
            name: "luigi",
            version: "2.2.0",
            requirements: [{
              requirement: "==2.2.0",
              file: "more_requirements.txt",
              groups: ["dependencies"],
              source: nil
            }],
            package_manager: "uv"
          ),
          Dependabot::Dependency.new(
            name: "psycopg2",
            version: "2.6.1",
            requirements: [{
              requirement: "==2.6.1",
              file: "more_requirements.txt",
              groups: ["dependencies"],
              source: nil
            }],
            package_manager: "uv"
          ),
          Dependabot::Dependency.new(
            name: "pytest",
            version: "3.4.0",
            requirements: [{
              requirement: "==3.4.0",
              file: "more_requirements.txt",
              groups: ["dependencies"],
              source: nil
            }],
            package_manager: "uv"
          )
        )
      end
    end

    context "with a pip-compile file" do
      let(:files) { [manifest_file, generated_file] }
      let(:manifest_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.in",
          content: fixture("pip_compile_files", manifest_fixture_name)
        )
      end
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.txt",
          content: fixture("requirements", generated_fixture_name)
        )
      end
      let(:manifest_fixture_name) { "unpinned.in" }
      let(:generated_fixture_name) { "pip_compile_unpinned.txt" }

      its(:length) { is_expected.to eq(13) }

      describe "top level dependencies" do
        subject(:dependencies) { parser.parse.select(&:top_level?) }

        its(:length) { is_expected.to eq(5) }

        describe "the first dependency" do
          subject(:dependency) { dependencies.first }

          it "has the right details" do
            expect(dependency).to be_a(Dependabot::Dependency)
            expect(dependency.name).to eq("attrs")
            expect(dependency.version).to eq("17.3.0")
            expect(dependency.requirements).to eq(
              [{
                requirement: nil,
                file: "requirements/test.in",
                groups: ["dependencies"],
                source: nil
              }]
            )
          end
        end

        context "with filenames that can't be figured out" do
          let(:generated_file) do
            Dependabot::DependencyFile.new(
              name: "requirements.txt",
              content: fixture("requirements", generated_fixture_name)
            )
          end

          describe "the first dependency" do
            subject(:dependency) { dependencies.first }

            it "has the right details" do
              expect(dependency).to be_a(Dependabot::Dependency)
              expect(dependency.name).to eq("apipkg")
              expect(dependency.version).to eq("1.4")
              expect(dependency.requirements).to eq(
                [{
                  requirement: "==1.4",
                  file: "requirements.txt",
                  groups: ["dependencies"],
                  source: nil
                }]
              )
            end
          end

          describe "the second dependency" do
            subject(:dependency) { dependencies[1] }

            it "has the right details" do
              expect(dependency).to be_a(Dependabot::Dependency)
              expect(dependency.name).to eq("attrs")
              expect(dependency.version).to eq("17.3.0")
              expect(dependency.requirements).to contain_exactly(
                {
                  requirement: nil,
                  file: "requirements/test.in",
                  groups: ["dependencies"],
                  source: nil
                },
                {
                  requirement: "==17.3.0",
                  file: "requirements.txt",
                  groups: ["dependencies"],
                  source: nil
                }
              )
            end
          end
        end

        context "with a version bound" do
          let(:manifest_fixture_name) { "bounded.in" }
          let(:generated_fixture_name) { "pip_compile_bounded.txt" }

          describe "the first dependency" do
            subject(:dependency) { dependencies.first }

            it "has the right details" do
              expect(dependency).to be_a(Dependabot::Dependency)
              expect(dependency.name).to eq("attrs")
              expect(dependency.version).to eq("17.3.0")
              expect(dependency.requirements).to eq(
                [{
                  requirement: "<=17.4.0",
                  file: "requirements/test.in",
                  groups: ["dependencies"],
                  source: nil
                }]
              )
            end
          end

          it "returns the correct ecosystem and package manager set" do
            ecosystem = parser.ecosystem
            expect(ecosystem.name).to eq("uv")
            expect(ecosystem.package_manager.name).to eq("uv")
            file_path = File.expand_path("../../../helpers/requirements.txt", __dir__)
            uv_version = File.foreach(file_path).find { |line| line =~ /^uv==/ }.split("==").last.strip
            expect(ecosystem.package_manager.version.to_s).to eq(uv_version)
            expect(ecosystem.language.name).to eq("python")
          end
        end
      end

      context "with a mismatching name" do
        let(:generated_file) do
          Dependabot::DependencyFile.new(
            name: "requirements/test-funky.txt",
            content: fixture("requirements", generated_fixture_name)
          )
        end
        let(:generated_fixture_name) { "pip_compile_unpinned_renamed.txt" }

        describe "top level dependencies" do
          subject(:dependencies) { parser.parse.select(&:top_level?) }

          its(:length) { is_expected.to eq(5) }
        end
      end
    end

    context "with a pyproject file only" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: fixture("pyproject_files", "pyproject_1_0_0.toml")
        )
      end

      # pydantic (from project.dependencies)
      # setuptools (from build-system.requires)
      # setuptools-scm (from build-system.requires)
      its(:length) { is_expected.to eq(3) }
    end

    context "with dependencies pinned to uv sources" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: fixture("pyproject_files", "uv_mixed_sources.toml")
        )
      end

      # tagged-package survives: its tag gives an ordering, so the pin can be updated from the remote
      # rather than resolved against an index it is not on
      it "omits the dependencies pinned to a source that can never be updated" do
        expect(dependencies.map(&:name))
          .to contain_exactly(
            "requests",
            "local-package",
            "registry-package",
            "tagged-package",
            "setuptools",
            "wheel"
          )
      end
    end

    context "with dependencies pinned to a uv git source" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: fixture("pyproject_files", "uv_git_tag_sources.toml")
        )
      end

      # The requirement goes with the source: keeping the PEP 508 constraint makes
      # requirements_up_to_date? compare it against the newest tag, so a floor above that tag would
      # report the pin as current and it would never be updated
      it "drops the requirement of the ones it enriches, and keeps the others'" do
        expect(dependencies.map { |dep| [dep.name, dep.requirements.first[:requirement]] }).to eq(
          [
            ["requests", ">=2.31.0"],
            ["malformed-package", "*"],
            ["tagged-package", nil],
            ["acme-tagged-package", nil],
            ["other-tagged-package", nil],
            ["array-package", "*"],
            ["quoted-package", nil]
          ]
        )
      end

      it "gives a git source to every tag it can rewrite, and to nothing else" do
        expect(dependencies.map { |dep| [dep.name, dep.requirements.first[:source]] }).to eq(
          [
            ["requests", nil],
            ["malformed-package", nil],
            ["tagged-package", { type: "git", url: "https://github.com/example/tagged.git", ref: "1.2.3" }],
            ["acme-tagged-package",
             { type: "git", url: "https://github.com/example/acme-tagged.git", ref: "1.2.3" }],
            # The key is written `Other_Tagged_Package`; uv resolves it under PEP 508 normalisation
            ["other-tagged-package", { type: "git", url: "https://github.com/example/other.git", ref: "7.8.9" }],
            # Valid uv, in a form the rewrite cannot reach
            ["array-package", nil],
            # Quoting is the only legal spelling for a name carrying a dot, so it is supported
            ["quoted-package",
             { type: "git", url: "https://github.com/example/quoted.git", ref: "3.2.1" }]
          ]
        )
      end

      context "with the uv.lock a real repository has" do
        let(:files) { [pyproject, lockfile] }
        let(:lockfile) do
          Dependabot::DependencyFile.new(
            name: "uv.lock",
            content: fixture("uv_locks", "git_tag_sources.lock")
          )
        end

        # The version comes from the lock, and for a git pin it is the package's own distribution
        # version rather than a commit sha. Several shared code paths key on that difference, so the
        # shape tested without a lockfile is not the shape a repository actually has.
        it "carries the locked version alongside the git source" do
          dep = dependencies.find { |d| d.name == "tagged-package" }

          expect(dep.version).to eq("0.3.0")
          expect(dep.requirements.first[:source])
            .to eq(type: "git", url: "https://github.com/example/tagged.git", ref: "1.2.3")
        end
      end

      context "when a source carries a tag that is not a string" do
        let(:pyproject) do
          Dependabot::DependencyFile.new(
            name: "pyproject.toml",
            content: fixture("pyproject_files", "uv_git_tag_sources.toml").sub('tag = "1.2.3" }', "tag = 1.2 }")
          )
        end

        it "skips that entry rather than failing the whole manifest" do
          expect(dependencies.map(&:name)).to include("requests", "tagged-package")
          expect(dependencies.find { |dep| dep.name == "acme-tagged-package" }.requirements.first[:source])
            .to be_nil
        end
      end
    end

    context "with a pyproject.toml file with no dependencies" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: fixture("pyproject_files", "pyproject_1_0_0_nodeps.toml")
        )
      end

      # setuptools
      # setuptools-scm
      its(:length) { is_expected.to eq(2) }
    end

    context "with a pyproject.toml in poetry format and a lock file" do
      let(:files) { [pyproject, poetry_lock] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: fixture("pyproject_files", "basic_poetry_dependencies.toml")
        )
      end
      let(:poetry_lock) do
        Dependabot::DependencyFile.new(
          name: "poetry.lock",
          content: fixture("poetry_locks", "poetry.lock")
        )
      end

      its(:length) { is_expected.to eq(36) }

      describe "top level dependencies" do
        subject(:dependencies) { parser.parse.select(&:top_level?) }

        its(:length) { is_expected.to eq(15) }

        describe "the first dependency" do
          subject(:dependency) { dependencies.first }

          it "has the right details" do
            expect(dependency).to be_a(Dependabot::Dependency)
            expect(dependency.name).to eq("geopy")
            expect(dependency.version).to eq("1.14.0")
            expect(dependency.requirements).to eq(
              [{
                requirement: "^1.13",
                file: "pyproject.toml",
                groups: ["dependencies"],
                source: nil
              }]
            )
          end
        end
      end

      context "when dealing with a requirements.txt" do
        let(:files) { [pyproject, requirements] }
        let(:pyproject) do
          Dependabot::DependencyFile.new(
            name: "pyproject.toml",
            content: fixture("pyproject_files", "version_not_specified.toml")
          )
        end

        its(:length) { is_expected.to eq(6) }

        describe "the first dependency" do
          subject(:dependency) { dependencies.first }

          it "has the right details" do
            # requests is only in version_not_specified.toml
            expect(dependency).to be_a(Dependabot::Dependency)
            expect(dependency.name).to eq("requests")
            expect(dependency.version).to be_nil
            expect(dependency.requirements).to eq(
              [{
                requirement: "*",
                file: "pyproject.toml",
                groups: ["dependencies"],
                source: nil
              }]
            )
          end
        end

        describe "the second dependency" do
          subject(:dependency) { dependencies[1] }

          it "has the right details" do
            # pytest is in both files, it picks version to be the lowest
            expect(dependency).to be_a(Dependabot::Dependency)
            expect(dependency.name).to eq("pytest")
            expect(dependency.version).to eq("3.4.0")
            expect(dependency.requirements).to eq(
              [{
                requirement: "*",
                file: "pyproject.toml",
                groups: ["dependencies"],
                source: nil
              }, {
                requirement: "==3.4.0",
                file: "requirements.txt",
                groups: ["dependencies"],
                source: nil
              }]
            )
          end
        end

        describe "the third dependency" do
          subject(:dependency) { dependencies[2] }

          it "has the right details" do
            # psycopg2 only exists in version_specified.txt
            expect(dependency).to be_a(Dependabot::Dependency)
            expect(dependency.name).to eq("psycopg2")
            expect(dependency.version).to eq("2.6.1")
            expect(dependency.requirements).to eq(
              [{
                requirement: "==2.6.1",
                file: "requirements.txt",
                groups: ["dependencies"],
                source: nil
              }]
            )
          end
        end

        describe "a dependency in requirements.txt that only exists in the lockfile" do
          subject(:dependency) { dependencies.find { |d| d.name == "attrs" } }

          it "has the right details" do
            # attrs2 exists in version_not_specified.lock and version_specified.txt
            expect(dependency).to be_a(Dependabot::Dependency)
            expect(dependency.name).to eq("attrs")
            expect(dependency.version).to eq("18.0.0")
            # it only has 1 requirement since it isn't in version_not_specified.toml
            expect(dependency.requirements).to eq(
              [{
                requirement: "==18.0.0",
                file: "requirements.txt",
                groups: ["dependencies"],
                source: nil
              }]
            )
          end
        end
      end
    end

    context "with build-system requirements" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: fixture("pyproject_files", "build_system_pinned.toml")
        )
      end

      it "sets groups for build-system deps" do
        dep = dependencies.find { |d| d.name == "hatchling" }
        expect(dep).not_to be_nil
        req = dep.requirements.first
        expect(req[:groups]).to include("build-system")
      end
    end

    context "with a uv.lock file" do
      let(:files) { [pyproject, uv_lock] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: fixture("pyproject_files", "uv_simple.toml")
        )
      end
      let(:uv_lock) do
        Dependabot::DependencyFile.new(
          name: "uv.lock",
          content: fixture("uv_locks", "simple.lock")
        )
      end

      its(:length) { is_expected.to eq(7) }

      it "does not report the project itself, which uv locks without a members list" do
        expect(dependencies.map(&:name)).not_to include("dependabot-uv")
      end

      describe "top level dependencies" do
        subject(:dependencies) { parser.parse.select(&:top_level?) }

        its(:length) { is_expected.to eq(3) }

        describe "the first dependency" do
          subject(:dependency) { dependencies.first }

          it "has the right details" do
            expect(dependency).to be_a(Dependabot::Dependency)
            expect(dependency.name).to eq("requests")
            expect(dependency.version).to eq("2.32.3")
            expect(dependency.requirements).to eq(
              [{
                requirement: ">=2.31.0",
                file: "pyproject.toml",
                groups: [],
                source: nil
              }]
            )
          end
        end
      end
    end

    context "with lockfile-only dependency records" do
      let(:files) { [pyproject, uv_lock] }
      let(:pyproject) { Dependabot::DependencyFile.new(name: "pyproject.toml", content: "") }
      let(:lockfile_name) { "uv.lock" }
      let(:uv_lock) { Dependabot::DependencyFile.new(name: lockfile_name, content: lockfile_content) }
      let(:lockfile_content) do
        <<~TOML
          package = [
            false,
            { name = "missing" },
            { name = false, version = "1" },
            { name = "Foo_Bar", version = "1.2", dependencies = false },
            { name = "other", version = "2" },
          ]
        TOML
      end

      it "skips absent values and non-object entries without reading graph fields" do
        expect(Dependabot.logger).not_to receive(:warn)
        expect(dependencies.map { |dep| [dep.name, dep.version, dep.requirements] })
          .to eq([["foo-bar", "1.2", []], ["other", "2", []]])
      end

      context "when a consumed field is malformed after a valid entry" do
        let(:lockfile_content) do
          <<~TOML
            package = [
              { name = "before", version = "1" },
              { name = "invalid", version = 2 },
              { name = "after", version = "3" },
            ]
          TOML
        end

        it "keeps earlier dependencies and logs the file failure" do
          expect(Dependabot.logger).to receive(:warn).with(/Error parsing uv.lock:/)
          expect(dependencies.map(&:name)).to eq(["before"])
        end
      end

      context "when package is an object instead of an array" do
        let(:lockfile_content) { 'package = { name = "ignored", version = "1" }' }

        it "retains the parser's empty result without a warning" do
          expect(Dependabot.logger).not_to receive(:warn)
          expect(dependencies).to eq([])
        end
      end

      context "when the lockfile is nested" do
        let(:lockfile_name) { "nested/uv.lock" }

        it "does not add nested lockfile dependencies" do
          expect(dependencies).to eq([])
        end
      end
    end

    context "with uv workspace member pyprojects" do
      let(:files) { [pyproject, workspace_member_pyproject] }
      let(:parsed_files) { [] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "workspace-root"
            version = "0.1.0"
            dependencies = [
              "requests>=2.31.0",
              "my-package",
            ]

            [tool.uv.workspace]
            members = ["packages/my-package"]

            [tool.uv.sources]
            my-package = { workspace = true }
          TOML
        )
      end
      let(:workspace_member_pyproject) do
        Dependabot::DependencyFile.new(
          name: "packages/my-package/pyproject.toml",
          support_file: true,
          content: <<~TOML
            [project]
            name = "my-package"
            version = "0.1.0"
            dependencies = [
              "click>=8.1.0",
            ]
          TOML
        )
      end

      before do
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess) do |function:, args:, **|
          raise "Unexpected helper function: #{function}" unless function == "parse_pep621_pep735_dependencies"

          pyproject_path = args.first
          parsed_files << pyproject_path

          case pyproject_path
          when "pyproject.toml"
            [
              {
                "name" => "requests",
                "version" => nil,
                "markers" => nil,
                "file" => "pyproject.toml",
                "requirement" => ">=2.31.0",
                "extras" => [],
                "requirement_type" => nil
              },
              {
                "name" => "my-package",
                "version" => nil,
                "markers" => nil,
                "file" => "pyproject.toml",
                "requirement" => "",
                "extras" => [],
                "requirement_type" => nil
              }
            ]
          when "packages/my-package/pyproject.toml"
            [
              {
                "name" => "click",
                "version" => nil,
                "markers" => nil,
                "file" => "packages/my-package/pyproject.toml",
                "requirement" => ">=8.1.0",
                "extras" => [],
                "requirement_type" => nil
              }
            ]
          else
            raise "Unexpected pyproject path: #{pyproject_path}"
          end
        end
      end

      it "parses fetched workspace member manifests with their own file paths" do
        dependency = dependencies.find { |dep| dep.name == "click" }

        expect(parsed_files).to contain_exactly("pyproject.toml", "packages/my-package/pyproject.toml")
        expect(dependency&.requirements).to eq(
          [{
            requirement: ">=8.1.0",
            file: "packages/my-package/pyproject.toml",
            groups: [],
            source: nil
          }]
        )
      end
    end

    context "with an editable path dependency that is not a workspace member" do
      let(:files) { [pyproject, editable_path_pyproject] }
      let(:parsed_files) { [] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service-c"
            version = "0.1.0"
            dependencies = [
              "click>=8.4.1",
              "pkg-b",
            ]

            [tool.uv.sources]
            pkg-b = { path = "../../packages/b", editable = true }
          TOML
        )
      end
      let(:editable_path_pyproject) do
        Dependabot::DependencyFile.new(
          name: "../../packages/b/pyproject.toml",
          support_file: true,
          content: <<~TOML
            [project]
            name = "pkg-b"
            version = "0.1.0"
            dependencies = [
              "only-in-b>=1.0.0",
            ]
          TOML
        )
      end

      before do
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess) do |function:, args:, **|
          raise "Unexpected helper function: #{function}" unless function == "parse_pep621_pep735_dependencies"

          pyproject_path = args.first
          parsed_files << pyproject_path

          case pyproject_path
          when "pyproject.toml"
            [
              {
                "name" => "click",
                "version" => nil,
                "markers" => nil,
                "file" => "pyproject.toml",
                "requirement" => ">=8.4.1",
                "extras" => [],
                "requirement_type" => nil
              }
            ]
          when "../../packages/b/pyproject.toml"
            [
              {
                "name" => "only-in-b",
                "version" => nil,
                "markers" => nil,
                "file" => "../../packages/b/pyproject.toml",
                "requirement" => ">=1.0.0",
                "extras" => [],
                "requirement_type" => nil
              }
            ]
          else
            raise "Unexpected pyproject path: #{pyproject_path}"
          end
        end
      end

      it "does not parse the editable package's manifest" do
        dependencies

        expect(parsed_files).to contain_exactly("pyproject.toml")
      end

      it "excludes dependencies declared only in the editable package" do
        expect(dependencies.map(&:name)).not_to include("only-in-b")
      end

      it "only records click's requirement from the consumer manifest" do
        dependency = dependencies.find { |dep| dep.name == "click" }

        expect(dependency&.requirements).to eq(
          [{
            requirement: ">=8.4.1",
            file: "pyproject.toml",
            groups: [],
            source: nil
          }]
        )
      end
    end

    context "with a workspace member that is excluded from the workspace" do
      let(:files) { [pyproject, excluded_member_pyproject] }
      let(:parsed_files) { [] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "workspace-root"
            version = "0.1.0"
            dependencies = [
              "click>=8.4.1",
            ]

            [tool.uv.workspace]
            members = ["packages/*"]
            exclude = ["packages/b"]
          TOML
        )
      end
      let(:excluded_member_pyproject) do
        Dependabot::DependencyFile.new(
          name: "packages/b/pyproject.toml",
          support_file: true,
          content: <<~TOML
            [project]
            name = "pkg-b"
            version = "0.1.0"
            dependencies = [
              "only-in-b>=1.0.0",
            ]
          TOML
        )
      end

      before do
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess) do |function:, args:, **|
          raise "Unexpected helper function: #{function}" unless function == "parse_pep621_pep735_dependencies"

          pyproject_path = args.first
          parsed_files << pyproject_path

          case pyproject_path
          when "pyproject.toml"
            [
              {
                "name" => "click",
                "version" => nil,
                "markers" => nil,
                "file" => "pyproject.toml",
                "requirement" => ">=8.4.1",
                "extras" => [],
                "requirement_type" => nil
              }
            ]
          when "packages/b/pyproject.toml"
            [
              {
                "name" => "only-in-b",
                "version" => nil,
                "markers" => nil,
                "file" => "packages/b/pyproject.toml",
                "requirement" => ">=1.0.0",
                "extras" => [],
                "requirement_type" => nil
              }
            ]
          else
            raise "Unexpected pyproject path: #{pyproject_path}"
          end
        end
      end

      it "does not parse the excluded member's manifest" do
        dependencies

        expect(parsed_files).to contain_exactly("pyproject.toml")
      end

      it "excludes dependencies declared only in the excluded member" do
        expect(dependencies.map(&:name)).not_to include("only-in-b")
      end
    end

    context "with a uv workspace whose root depends on a member package" do
      let(:files) { [pyproject, member_pyproject, uv_lock] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "uv-test-root"
            version = "0.1.0"
            requires-python = ">=3.9"
            dependencies = ["uv-test-sub"]

            [tool.uv.sources]
            uv-test-sub = { workspace = true }

            [tool.uv.workspace]
            members = ["packages/*"]
          TOML
        )
      end
      let(:member_pyproject) do
        Dependabot::DependencyFile.new(
          name: "packages/sub/pyproject.toml",
          support_file: true,
          content: <<~TOML
            [project]
            name = "uv-test-sub"
            version = "0.1.0"
            requires-python = ">=3.9"
            dependencies = ["boto3>=1.42.30"]
          TOML
        )
      end
      let(:uv_lock) do
        Dependabot::DependencyFile.new(
          name: "uv.lock",
          content: <<~TOML
            version = 1
            revision = 3
            requires-python = ">=3.9"

            [manifest]
            members = [
                "uv-test-root",
                "uv-test-sub",
            ]

            [[package]]
            name = "boto3"
            version = "1.42.33"
            source = { registry = "https://pypi.org/simple" }

            [[package]]
            name = "uv-test-root"
            version = "0.1.0"
            source = { virtual = "." }
            dependencies = [
                { name = "uv-test-sub" },
            ]

            [package.metadata]
            requires-dist = [{ name = "uv-test-sub", editable = "packages/sub" }]

            [[package]]
            name = "uv-test-sub"
            version = "0.1.0"
            source = { editable = "packages/sub" }
            dependencies = [
                { name = "boto3" },
            ]

            [package.metadata]
            requires-dist = [{ name = "boto3", specifier = ">=1.42.30" }]
          TOML
        )
      end

      it "reports the members' external dependencies but not the members themselves" do
        expect(dependencies.map { |dep| [dep.name, dep.version, dep.requirements] }).to eq(
          [["boto3", "1.42.33", [{
            requirement: ">=1.42.30",
            file: "packages/sub/pyproject.toml",
            groups: [],
            source: nil
          }]]]
        )
      end
    end

    context "with workspace members that depend on each other" do
      let(:files) { [pyproject, member_a_pyproject, member_b_pyproject, member_c_pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "workspace-root"
            version = "0.1.0"
            dependencies = []

            [tool.uv.sources]
            pkg-b = { workspace = true }

            [tool.uv.workspace]
            members = ["packages/*"]
          TOML
        )
      end
      let(:member_a_pyproject) do
        Dependabot::DependencyFile.new(
          name: "packages/a/pyproject.toml",
          support_file: true,
          content: <<~TOML
            [project]
            name = "pkg-a"
            version = "0.1.0"
            dependencies = ["pkg-b", "requests>=2.31.0"]
          TOML
        )
      end
      let(:member_b_pyproject) do
        Dependabot::DependencyFile.new(
          name: "packages/b/pyproject.toml",
          support_file: true,
          content: <<~TOML
            [project]
            name = "pkg-b"
            version = "0.1.0"
            dependencies = ["click>=8.1.0"]
          TOML
        )
      end
      let(:member_c_pyproject) do
        Dependabot::DependencyFile.new(
          name: "packages/c/pyproject.toml",
          support_file: true,
          content: <<~TOML
            [project]
            name = "pkg-c"
            version = "0.1.0"
            dependencies = ["pkg-b>=1.0"]

            [tool.uv.sources]
            pkg-b = { index = "internal" }

            [[tool.uv.index]]
            name = "internal"
            url = "https://example.com/simple"
          TOML
        )
      end

      it "skips a member that another member gets from the root's workspace source" do
        expect(dependencies.map(&:name)).to contain_exactly("click", "pkg-b", "requests")
        expect(dependencies.find { |dep| dep.name == "pkg-b" }.requirements.map { |req| req[:file] })
          .to eq(["packages/c/pyproject.toml"])
      end
    end

    context "with a malformed workspace member manifest" do
      let(:files) { [pyproject, malformed_member] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "workspace-root"
            version = "0.1.0"

            [tool.uv.workspace]
            members = ["packages/*"]
          TOML
        )
      end
      let(:malformed_member) do
        Dependabot::DependencyFile.new(
          name: "packages/member/pyproject.toml",
          support_file: true,
          content: "[project\nname = 'member'\n"
        )
      end

      it "raises DependencyFileNotParseable with the member path" do
        expect { dependencies }.to raise_error(
          Dependabot::DependencyFileNotParseable,
          %r{/packages/member/pyproject\.toml}
        )
      end
    end

    context "with a workspace source given as a list of entries" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"
            dependencies = ["shared-lib", "requests>=2.31.0"]

            [tool.uv.sources]
            shared-lib = [{ workspace = "../shared" }]
          TOML
        )
      end

      it "skips the package sourced from another workspace" do
        expect(dependencies.map(&:name)).to eq(["requests"])
      end

      context "when the project is locked" do
        let(:files) { [pyproject, uv_lock] }
        let(:uv_lock) do
          Dependabot::DependencyFile.new(
            name: "uv.lock",
            content: <<~TOML
              version = 1
              requires-python = ">=3.12"

              [[package]]
              name = "requests"
              version = "2.32.3"
              source = { registry = "https://pypi.org/simple" }

              [[package]]
              name = "service"
              version = "0.1.0"
              source = { virtual = "." }
              dependencies = [
                  { name = "requests" },
                  { name = "shared-lib", marker = "sys_platform == 'linux'" },
              ]

              [[package]]
              name = "shared-lib"
              version = "1.0.0"
              source = { editable = "../shared/packages/shared-lib" }
            TOML
          )
        end

        it "does not report the package from the other workspace's checkout" do
          expect(dependencies.map { |dep| [dep.name, dep.version] }).to eq([%w(requests 2.32.3)])
        end
      end
    end

    context "with a workspace source limited by a marker" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"
            dependencies = ["shared-lib>=1.0"]

            [tool.uv.sources]
            shared-lib = { workspace = "../shared", marker = "sys_platform == 'linux'" }
          TOML
        )
      end

      it "reports the requirement resolved from the index elsewhere" do
        expect(dependencies.map { |dep| [dep.name, dep.requirements.map { |req| req[:requirement] }] })
          .to eq([["shared-lib", [">=1.0"]]])
      end
    end

    context "with a workspace source limited to a dependency group" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"
            dependencies = ["shared-lib>=1.0"]

            [tool.uv.sources]
            shared-lib = { workspace = "../shared", group = "dev" }
          TOML
        )
      end

      it "reports the requirement resolved from the index outside that group" do
        expect(dependencies.map { |dep| [dep.name, dep.requirements.map { |req| req[:requirement] }] })
          .to eq([["shared-lib", [">=1.0"]]])
      end
    end

    context "when the workspace source group matches the dependency group" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"

            [dependency-groups]
            dev = ["shared-lib>=1.0"]

            [tool.uv.sources]
            shared-lib = { workspace = true, group = "dev" }
          TOML
        )
      end

      it "does not report the workspace package as a standalone dependency" do
        expect(dependencies.map(&:name)).to be_empty
      end
    end

    context "when one dependency group includes another" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"

            [dependency-groups]
            base = ["shared-lib>=1.0"]
            dev = [{ include-group = "base" }]

            [tool.uv.sources]
            shared-lib = { workspace = true, group = "base" }
          TOML
        )
      end

      it "matches the including group's source selector" do
        expect(dependencies.map(&:name)).to eq(["shared-lib"])
      end
    end

    context "when an included dependency group uses a normalized name" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"

            [dependency-groups]
            dev-tools = ["shared-lib>=1.0"]
            dev = [{ include-group = "Dev_Tools" }]

            [tool.uv.sources]
            shared-lib = { workspace = true, group = "dev-tools" }
          TOML
        )
      end

      it "reports the dependency resolved from the index in the including group" do
        expect(dependencies.map(&:name)).to include("shared-lib")
      end
    end

    context "when the workspace source group differs only by PEP 735 normalization" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"

            [dependency-groups]
            test_tools = ["shared-lib>=1.0"]

            [tool.uv.sources]
            shared-lib = { workspace = true, group = "test-tools" }
          TOML
        )
      end

      it "matches normalized dependency group names" do
        expect(dependencies.map(&:name)).to be_empty
      end
    end

    context "when a group selector names a build-system requirement type" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"

            [build-system]
            requires = ["shared-lib>=1.0"]
            build-backend = "setuptools.build_meta"

            [tool.uv.sources]
            shared-lib = { workspace = true, group = "build-system" }
          TOML
        )
      end

      it "does not treat a build-system requirement as a dependency-group member" do
        dependency = dependencies.find { |dep| dep.name == "shared-lib" }

        expect(dependency&.requirements&.first&.fetch(:groups)).to eq(["build-system"])
      end
    end

    context "when the workspace source extra matches the optional dependency group" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"

            [project.optional-dependencies]
            dev = ["shared-lib>=1.0"]

            [tool.uv.sources]
            shared-lib = { workspace = true, extra = "dev" }
          TOML
        )
      end

      it "does not report the workspace package as a standalone dependency" do
        expect(dependencies.map(&:name)).to be_empty
      end
    end

    context "when the workspace source extra differs only by PEP 685 normalization" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"

            [project.optional-dependencies]
            test_tools = ["shared-lib>=1.0"]

            [tool.uv.sources]
            shared-lib = { workspace = true, extra = "test-tools" }
          TOML
        )
      end

      it "matches normalized optional dependency group names" do
        expect(dependencies.map(&:name)).to be_empty
      end
    end

    context "when the workspace source marker matches the dependency marker" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"
            dependencies = ["shared-lib>=1.0; sys_platform == 'linux'"]

            [tool.uv.sources]
            shared-lib = { workspace = true, marker = "sys_platform == 'linux'" }
          TOML
        )
      end

      it "does not report the workspace package as a standalone dependency" do
        expect(dependencies.map(&:name)).to be_empty
      end
    end

    context "when a workspace source marker cannot be normalized" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"
            dependencies = ["shared-lib>=1.0; sys_platform == 'linux'"]

            [tool.uv.sources]
            shared-lib = { workspace = true, marker = "invalid marker" }
          TOML
        )
      end

      before do
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess).and_call_original
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
          .with(hash_including(function: "normalize_markers"))
          .and_raise(
            Dependabot::SharedHelpers::HelperSubprocessFailed.new(
              message: "Invalid marker",
              error_context: {}
            )
          )
      end

      it "reports the dependency rather than filtering it out" do
        expect(dependencies.map(&:name)).to include("shared-lib")
      end
    end

    context "when one workspace source marker is invalid" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"
            dependencies = [
              "invalid-lib>=1.0; sys_platform == 'linux'",
              "workspace-lib>=1.0; sys_platform == 'linux'",
            ]

            [tool.uv.sources]
            invalid-lib = { workspace = true, marker = "invalid marker" }
            workspace-lib = { workspace = true, marker = "sys_platform == 'linux'" }
          TOML
        )
      end

      before do
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess).and_call_original
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
          .with(hash_including(function: "normalize_markers"))
          .and_return([nil, 'sys_platform == "linux"'])
      end

      it "keeps valid marker filtering and the invalid-marker dependency" do
        expect(dependencies.map(&:name)).to eq(["invalid-lib"])
      end
    end

    context "when the dependency marker is narrower than the workspace source marker" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"
            dependencies = ["shared-lib>=1.0; sys_platform == 'linux' and platform_machine == 'x86_64'"]

            [tool.uv.sources]
            shared-lib = { workspace = true, marker = "sys_platform == 'linux'" }
          TOML
        )
      end

      it "does not report the workspace package as a standalone dependency" do
        expect(dependencies.map(&:name)).to be_empty
      end
    end

    context "when the dependency marker conjunction contains 'and' inside a value" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"
            dependencies = ["shared-lib>=1.0; platform_release == 'a and b' and sys_platform == 'linux'"]

            [tool.uv.sources]
            shared-lib = { workspace = true, marker = "platform_release == 'a and b'" }
          TOML
        )
      end

      it "matches the source condition without splitting the value" do
        expect(dependencies.map(&:name)).to be_empty
      end
    end

    context "when the dependency marker includes an alternative outside the workspace source marker" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"
            dependencies = [
              "shared-lib>=1.0; sys_platform == 'linux' and platform_machine == 'x86_64' or sys_platform == 'darwin'",
            ]

            [tool.uv.sources]
            shared-lib = { workspace = true, marker = "sys_platform == 'linux'" }
          TOML
        )
      end

      it "reports the dependency resolved from the index outside the workspace source marker" do
        expect(dependencies.map(&:name)).to include("shared-lib")
      end
    end

    context "when identical source and dependency markers contain alternatives" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"
            dependencies = ["shared-lib>=1.0; sys_platform == 'linux' or sys_platform == 'darwin'"]

            [tool.uv.sources]
            shared-lib = { workspace = true, marker = "sys_platform == 'linux' or sys_platform == 'darwin'" }
          TOML
        )
      end

      it "does not report the workspace package as a standalone dependency" do
        expect(dependencies.map(&:name)).to be_empty
      end
    end

    context "when equivalent workspace source and requirement markers use different formatting" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"
            dependencies = ["shared-lib>=1.0; sys_platform=='linux'"]

            [tool.uv.sources]
            shared-lib = { workspace = true, marker = "sys_platform=='linux'" }
          TOML
        )
      end

      it "matches markers after PEP 508 canonicalization" do
        expect(dependencies.map(&:name)).to be_empty
      end
    end

    context "when several requirements use the same manifest source table" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"
            dependencies = [
              "first-lib>=1.0; sys_platform == 'linux'",
              "second-lib>=1.0; sys_platform == 'linux'",
            ]

            [tool.uv.sources]
            first-lib = { workspace = true, marker = "sys_platform == 'linux'" }
            second-lib = { workspace = true, marker = "sys_platform == 'linux'" }
          TOML
        )
      end

      it "normalizes the manifest's source markers once" do
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess).and_call_original

        dependencies

        expect(Dependabot::SharedHelpers).to have_received(:run_helper_subprocess)
          .with(hash_including(function: "normalize_markers"))
          .once
      end
    end

    context "when workspace members share root source markers" do
      let(:files) { [pyproject, member_a, member_b, uv_lock] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "root"
            version = "0.1.0"
            dependencies = []

            [tool.uv.sources]
            shared-lib = { workspace = true, marker = "sys_platform == 'linux'" }

            [tool.uv.workspace]
            members = ["packages/*"]
          TOML
        )
      end
      let(:member_a) do
        Dependabot::DependencyFile.new(
          name: "packages/a/pyproject.toml",
          support_file: true,
          content: <<~TOML
            [project]
            name = "a"
            version = "0.1.0"
            dependencies = ["shared-lib; sys_platform == 'linux'"]
          TOML
        )
      end
      let(:member_b) do
        Dependabot::DependencyFile.new(
          name: "packages/b/pyproject.toml",
          support_file: true,
          content: <<~TOML
            [project]
            name = "b"
            version = "0.1.0"
            dependencies = ["shared-lib; sys_platform == 'linux'"]
          TOML
        )
      end
      let(:uv_lock) do
        Dependabot::DependencyFile.new(
          name: "uv.lock",
          content: <<~TOML
            version = 1
            [[package]]
            name = "shared-lib"
            version = "1.0.0"
            source = { editable = "packages/shared" }
          TOML
        )
      end

      it "normalizes the root source markers once across members and lockfile parsing" do
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess).and_call_original

        expect(dependencies).to be_empty
        expect(Dependabot::SharedHelpers).to have_received(:run_helper_subprocess)
          .with(hash_including(function: "normalize_markers"))
          .once
      end
    end

    context "with a workspace source limited to an extra" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"
            dependencies = ["shared-lib>=1.0"]

            [tool.uv.sources]
            shared-lib = { workspace = "../shared", extra = "dev" }
          TOML
        )
      end

      it "reports the requirement resolved from the index outside that extra" do
        expect(dependencies.map { |dep| [dep.name, dep.requirements.map { |req| req[:requirement] }] })
          .to eq([["shared-lib", [">=1.0"]]])
      end
    end

    context "with a source list mixing a workspace and an index" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"
            dependencies = ["shared-lib>=1.0"]

            [tool.uv.sources]
            shared-lib = [
              { workspace = true, marker = "sys_platform == 'linux'" },
              { index = "internal", marker = "sys_platform != 'linux'" },
            ]

            [[tool.uv.index]]
            name = "internal"
            url = "https://example.com/simple"
          TOML
        )
      end

      it "still reports the requirement resolved from the index" do
        expect(dependencies.map { |dep| [dep.name, dep.requirements.map { |req| req[:requirement] }] })
          .to eq([["shared-lib", [">=1.0"]]])
      end

      context "when the project is locked" do
        let(:files) { [pyproject, uv_lock] }
        let(:uv_lock) do
          Dependabot::DependencyFile.new(
            name: "uv.lock",
            content: <<~TOML
              version = 1
              requires-python = ">=3.12"

              [[package]]
              name = "service"
              version = "0.1.0"
              source = { virtual = "." }
              dependencies = [
                  { name = "shared-lib", marker = "sys_platform == 'linux'" },
                  { name = "shared-lib", marker = "sys_platform != 'linux'" },
              ]

              [[package]]
              name = "shared-lib"
              version = "1.0.0"
              source = { editable = "packages/shared-lib" }

              [[package]]
              name = "shared-lib"
              version = "1.2.0"
              source = { registry = "https://example.com/simple" }
            TOML
          )
        end

        it "keeps the dependency and its requirement" do
          expect(dependencies.map(&:name)).to eq(["shared-lib"])
          expect(dependencies.first.requirements.map { |req| req[:requirement] }).to include(">=1.0")
        end
      end
    end

    context "when a scoped workspace source and an index version are both locked" do
      let(:files) { [pyproject, uv_lock] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"

            [dependency-groups]
            dev = ["shared-lib>=1.0"]

            [tool.uv.sources]
            shared-lib = [
              { workspace = true, group = "dev" },
              { index = "internal", group = "prod" },
            ]
          TOML
        )
      end
      let(:uv_lock) do
        Dependabot::DependencyFile.new(
          name: "uv.lock",
          content: <<~TOML
            version = 1
            requires-python = ">=3.12"

            [[package]]
            name = "service"
            version = "0.1.0"
            source = { virtual = "." }

            [[package]]
            name = "shared-lib"
            version = "1.0.0"
            source = { editable = "../shared/packages/shared-lib" }

            [[package]]
            name = "shared-lib"
            version = "1.2.0"
            source = { registry = "https://example.com/simple" }
          TOML
        )
      end

      it "filters only the workspace checkout and keeps the registry version" do
        expect(dependencies.map { |dep| [dep.name, dep.version] }).to eq([["shared-lib", "1.2.0"]])
      end
    end

    context "when a support manifest outside the workspace sources a lockfile dependency" do
      let(:files) { [pyproject, unrelated_pyproject, uv_lock] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"
            dependencies = ["shared-lib>=1.0"]
          TOML
        )
      end
      let(:unrelated_pyproject) do
        Dependabot::DependencyFile.new(
          name: "tools/pyproject.toml",
          support_file: true,
          content: <<~TOML
            [project]
            name = "tools"
            version = "0.1.0"

            [tool.uv.sources]
            shared-lib = { workspace = true }
          TOML
        )
      end
      let(:uv_lock) do
        Dependabot::DependencyFile.new(
          name: "uv.lock",
          content: <<~TOML
            version = 1
            requires-python = ">=3.12"

            [[package]]
            name = "shared-lib"
            version = "1.2.0"
            source = { editable = "../shared-lib" }
          TOML
        )
      end

      before do
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
          .with(hash_including(function: "parse_pep621_pep735_dependencies"))
          .and_return([{
            "name" => "shared-lib",
            "version" => nil,
            "markers" => nil,
            "file" => "pyproject.toml",
            "requirement" => ">=1.0",
            "extras" => [],
            "requirement_type" => nil
          }])
      end

      it "does not let the unrelated manifest hide the lockfile version" do
        expect(dependencies.map { |dep| [dep.name, dep.version] }).to eq([["shared-lib", "1.2.0"]])
      end
    end

    context "with a locked path dependency alongside a workspace" do
      let(:files) { [pyproject, uv_lock] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"
            dependencies = ["local-lib>=0.1", "shared-lib"]

            [tool.uv.sources]
            local-lib = { path = "../local-lib", editable = true }
            shared-lib = { workspace = "../shared" }
          TOML
        )
      end
      let(:uv_lock) do
        Dependabot::DependencyFile.new(
          name: "uv.lock",
          content: <<~TOML
            version = 1
            requires-python = ">=3.12"

            [[package]]
            name = "local-lib"
            version = "0.1.0"
            source = { editable = "../local-lib" }

            [[package]]
            name = "service"
            version = "0.1.0"
            source = { virtual = "." }
            dependencies = [
                { name = "local-lib" },
                { name = "shared-lib" },
            ]

            [[package]]
            name = "shared-lib"
            version = "1.0.0"
            source = { editable = "../shared/packages/shared-lib" }
          TOML
        )
      end

      it "reports the path dependency with its lock version and requirement" do
        expect(dependencies.map { |dep| [dep.name, dep.version] }).to eq([["local-lib", "0.1.0"]])
        expect(dependencies.first.requirements.map { |req| req[:requirement] }).to include(">=0.1")
      end
    end

    context "with a member that sources a root workspace package by path" do
      let(:files) { [pyproject, member, uv_lock] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"
            dependencies = ["member"]

            [tool.uv.sources]
            member = { workspace = true }
            shared-lib = { workspace = "../shared" }

            [tool.uv.workspace]
            members = ["packages/member"]
          TOML
        )
      end
      let(:member) do
        Dependabot::DependencyFile.new(
          name: "packages/member/pyproject.toml",
          support_file: true,
          content: <<~TOML
            [project]
            name = "member"
            version = "0.1.0"
            dependencies = ["shared-lib>=1.0"]

            [tool.uv.sources]
            shared-lib = { path = "../../vendor/shared-lib", editable = true }
          TOML
        )
      end
      let(:uv_lock) do
        Dependabot::DependencyFile.new(
          name: "uv.lock",
          content: <<~TOML
            version = 1
            requires-python = ">=3.12"

            [manifest]
            members = ["member", "service"]

            [[package]]
            name = "member"
            version = "0.1.0"
            source = { editable = "packages/member" }
            dependencies = [{ name = "shared-lib" }]

            [[package]]
            name = "service"
            version = "0.1.0"
            source = { virtual = "." }
            dependencies = [{ name = "member" }]

            [[package]]
            name = "shared-lib"
            version = "1.0.0"
            source = { editable = "vendor/shared-lib" }
          TOML
        )
      end

      it "reports the path dependency with its lock version" do
        expect(dependencies.map { |dep| [dep.name, dep.version] }).to eq([["shared-lib", "1.0.0"]])
      end

      context "when the path dependency is a virtual project" do
        let(:uv_lock) do
          Dependabot::DependencyFile.new(
            name: "uv.lock",
            content: super().content.sub(
              'source = { editable = "vendor/shared-lib" }',
              'source = { virtual = "vendor/shared-lib" }'
            )
          )
        end

        it "retains its locked version" do
          expect(dependencies.map { |dep| [dep.name, dep.version] }).to eq([["shared-lib", "1.0.0"]])
        end
      end
    end

    context "with a side manifest that repeats a key" do
      let(:files) { [pyproject, side_pyproject, uv_lock] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: <<~TOML
            [project]
            name = "service"
            version = "0.1.0"
            dependencies = ["requests>=2.31.0"]
          TOML
        )
      end
      let(:side_pyproject) do
        Dependabot::DependencyFile.new(
          name: "tools/pyproject.toml",
          support_file: true,
          content: <<~TOML
            [project]
            name = "tools"
            name = "tools"
          TOML
        )
      end
      let(:uv_lock) do
        Dependabot::DependencyFile.new(
          name: "uv.lock",
          content: <<~TOML
            version = 1
            requires-python = ">=3.12"

            [[package]]
            name = "requests"
            version = "2.32.3"
            source = { registry = "https://pypi.org/simple" }
          TOML
        )
      end

      it "still reads the lockfile" do
        expect(dependencies.map { |dep| [dep.name, dep.version] }).to eq([%w(requests 2.32.3)])
      end
    end
  end

  describe "#run_in_parsed_context" do
    let(:pyproject_content) { fixture("pyproject_files", "uv_dependency_grapher.toml") }
    let(:pyproject) do
      Dependabot::DependencyFile.new(
        name: "pyproject.toml",
        content: pyproject_content,
        directory: "/"
      )
    end
    let(:files) { [pyproject] }

    it "passes commands with allow_unsafe_shell_command so shell operators are preserved" do
      allow(parser).to receive(:setup_python_environment)
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_return("output")

      parser.run_in_parsed_context("pyenv exec uv lock --color never --no-progress && cat uv.lock")

      expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
        .with("pyenv exec uv lock --color never --no-progress && cat uv.lock",
              allow_unsafe_shell_command: true)
    end
  end

  describe "#write_temporary_dependency_files" do
    subject(:write_temporary_dependency_files) { parser.send(:write_temporary_dependency_files) }

    let(:pyproject) do
      Dependabot::DependencyFile.new(
        name: "pyproject.toml",
        content: <<~TOML
          [project]
          name = "example"
          version = "0.1.0"
          license = { file = "LICENSE.txt" }
          dependencies = ["requests==2.31.0"]
        TOML
      )
    end
    let(:license_file) do
      Dependabot::DependencyFile.new(
        name: "LICENSE.txt",
        support_file: true,
        content: <<~LICENSE
          MIT License

          Copyright (c) 2024 Example

          Permission is hereby granted, free of charge, to any person obtaining a copy
          of this software and associated documentation files (the "Software"), to deal
          in the Software without restriction, including without limitation the rights
          to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
          copies of the Software, and to permit persons to whom the Software is furnished
          to do so, subject to the following conditions:
        LICENSE
      )
    end
    let(:requirements_txt) do
      Dependabot::DependencyFile.new(
        name: "requirements.txt",
        content: "requests==2.31.0\n"
      )
    end
    let(:files) { [pyproject, license_file, requirements_txt] }

    around do |example|
      Dependabot::SharedHelpers.in_a_temporary_directory { example.run }
    end

    it "does not write non-requirements .txt support files like LICENSE.txt" do
      write_temporary_dependency_files

      expect(File.exist?("requirements.txt")).to be(true)
      expect(File.exist?("pyproject.toml")).to be(true)
      expect(File.exist?("LICENSE.txt")).to be(false)
    end

    context "when a support .txt file looks like a requirements file" do
      let(:license_file) do
        Dependabot::DependencyFile.new(
          name: "constraints-extra.txt",
          support_file: true,
          content: "requests==2.31.0\n"
        )
      end

      it "still writes the support file" do
        write_temporary_dependency_files

        expect(File.exist?("constraints-extra.txt")).to be(true)
      end
    end

    context "when the support file's name contains 'requirements'" do
      let(:license_file) do
        Dependabot::DependencyFile.new(
          name: "extra-requirements.txt",
          support_file: true,
          content: "some-garbage-but-named-requirements"
        )
      end

      it "writes the file based on its name" do
        write_temporary_dependency_files

        expect(File.exist?("extra-requirements.txt")).to be(true)
      end
    end
  end
end
