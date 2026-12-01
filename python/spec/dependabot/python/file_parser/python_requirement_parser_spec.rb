# typed: false
# Sorbet cannot resolve child-context file fixtures. https://srb.help/7003
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency_file"
require "dependabot/python/file_parser/python_requirement_parser"

RSpec.describe Dependabot::Python::FileParser::PythonRequirementParser do
  let(:parser) { described_class.new(dependency_files: files) }

  describe "#user_specified_requirements" do
    subject(:user_specified_requirements) { parser.user_specified_requirements }

    context "with pip compile files" do
      let(:files) { [in_file, txt_file] }
      let(:in_file) do
        Dependabot::DependencyFile.new(
          name: "requirements.in",
          content: fixture("pip_compile_files", "python_header.in")
        )
      end
      let(:txt_file) do
        Dependabot::DependencyFile.new(
          name: "requirements.txt",
          content: fixture("requirements", fixture_name)
        )
      end
      let(:fixture_name) { "python_header.txt" }

      it { is_expected.to eq(["3.8"]) }

      context "with lowercase header" do
        let(:fixture_name) { "python_header_lower.txt" }

        it { is_expected.to eq(["3.8"]) }
      end
    end

    context "with a .python-version file" do
      let(:files) { [python_version_file] }
      let(:python_version_file) do
        Dependabot::DependencyFile.new(
          name: ".python-version",
          content: python_version_body
        )
      end
      let(:python_version_body) { "3.6.2\n" }

      it { is_expected.to eq(["3.6.2"]) }

      context "when having a version unknown to pyenv" do
        let(:python_version_body) { "personal-3.6.2\n" }

        it { is_expected.to eq([]) }
      end

      context "when the file contains comments" do
        let(:python_version_body) { "# this is a comment\n3.6.2" }

        it { is_expected.to eq(["3.6.2"]) }
      end

      context "when the file contains inline comments" do
        let(:python_version_body) { "3.6.2 # this is a comment" }

        it { is_expected.to eq(["3.6.2"]) }
      end
    end

    context "with a setup.py file" do
      let(:files) { [setup_py] }
      let(:setup_py) do
        Dependabot::DependencyFile.new(
          name: "setup.py",
          content: setup_py_body
        )
      end
      let(:setup_py_body) { fixture("setup_files", fixture_name) }

      context "when including a python_requires line" do
        let(:fixture_name) { "impossible_imports.py" }

        it { is_expected.to eq([">=3.7"]) }
      end

      context "when not including a python_requires line" do
        let(:fixture_name) { "setup.py" }

        it { is_expected.to eq([]) }
      end

      context "when having a requirement that can't be parsed" do
        let(:fixture_name) { "unparseable_python_requires.py" }

        it { is_expected.to eq([]) }
      end
    end

    context "with a setup.cfg file" do
      let(:files) { [setup_cfg] }
      let(:setup_cfg) do
        Dependabot::DependencyFile.new(name: "setup.cfg", content: setup_cfg_body)
      end
      let(:setup_cfg_body) { "[options]\npython_requires = >=3.11,<3.12\n" }

      it { is_expected.to eq([">=3.11,<3.12"]) }

      context "without python_requires" do
        let(:setup_cfg_body) { "[options]\ninstall_requires = django\n" }

        it { is_expected.to eq([]) }
      end

      context "with an invalid requirement" do
        let(:setup_cfg_body) { "[options]\npython_requires = invalid\n" }

        it { is_expected.to eq([]) }
      end

      context "with an empty requirement" do
        let(:setup_cfg_body) { "[options]\npython_requires = \n" }

        it { is_expected.to eq([]) }
      end

      context "with python_requires outside the options section" do
        let(:setup_cfg_body) { "[options]\ninstall_requires = django\n[metadata]\npython_requires = >=3.11\n" }

        it { is_expected.to eq([]) }
      end

      context "with a commented-out requirement" do
        let(:setup_cfg_body) { "[options]\n# python_requires = >=3.11\n" }

        it { is_expected.to eq([]) }
      end

      context "with whitespace and a colon separator" do
        let(:setup_cfg_body) { "[options]\n  Python_Requires : >=3.11, <3.12 \r\n" }

        it { is_expected.to eq([">=3.11, <3.12"]) }
      end

      context "with a multiline requirement" do
        let(:setup_cfg_body) { "[options]\npython_requires = >=3.11,\n    <3.12\n" }

        it { is_expected.to eq([">=3.11, <3.12"]) }
      end

      context "with the requirement on the following line" do
        let(:setup_cfg_body) { "[options]\npython_requires =\n    >=3.11,<3.12\n" }

        it { is_expected.to eq([">=3.11,<3.12"]) }
      end

      context "with a dependency named python_requires" do
        let(:setup_cfg_body) { "[options]\ninstall_requires =\n    python_requires==3.11\n" }

        it { is_expected.to eq([]) }
      end

      context "with a continuation that resembles a Python requirement" do
        let(:setup_cfg_body) { "[options]\ninstall_requires = django\n  python_requires = >=3.11,<3.12\n" }

        it { is_expected.to eq([]) }
      end

      context "with a bare version that is not a valid specifier" do
        let(:setup_cfg_body) { "[options]\npython_requires = 3.11\n" }

        it { is_expected.to eq([]) }
      end

      context "with malformed configuration" do
        let(:setup_cfg_body) { "[options]\npython_requires = >=3.11\npython_requires = <3.12\n" }

        it { is_expected.to eq([]) }
      end

      context "with a Python requirement in setup.py as well" do
        let(:files) { [setup_cfg, setup_py] }
        let(:setup_py) do
          Dependabot::DependencyFile.new(name: "setup.py", content: 'setup(python_requires=">=3.12")')
        end

        it { is_expected.to eq([">=3.12", ">=3.11,<3.12"]) }
      end
    end

    context "with a pyproject.toml file" do
      let(:files) { [pyproject] }
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: pyproject_body
        )
      end

      context "with a string requires-python" do
        let(:pyproject_body) { "[project]\nrequires-python = \">=3.8\"\n" }

        it { is_expected.to eq([">=3.8"]) }
      end

      context "with an unquoted float requires-python" do
        let(:pyproject_body) { "[project]\nrequires-python = 3.12\n" }

        it { is_expected.to eq(["3.12"]) }
      end

      context "with an array python constraint (poetry)" do
        let(:pyproject_body) { "[tool.poetry.dependencies]\npython = [\"3.10.*\", \"3.11.*\"]\n" }

        it { is_expected.to eq([]) }
      end

      context "with an inline-table python constraint (poetry)" do
        let(:pyproject_body) { "[tool.poetry.dependencies]\npython = { uuid = \"11.1.1\" }\n" }

        it { is_expected.to eq([]) }
      end
    end
  end
end
