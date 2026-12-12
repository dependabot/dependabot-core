# typed: false
# Sorbet cannot resolve examples generated from unsupported TOML containers. https://srb.help/7003
# frozen_string_literal: true

require "spec_helper"
require "dependabot/python/file_parser/pyproject_document"

RSpec.describe Dependabot::Python::FileParser::PyprojectDocument do
  subject(:document) { described_class.from_file(file) }

  let(:file) do
    Dependabot::DependencyFile.new(
      name: "pyproject.toml",
      content: content
    )
  end
  let(:content) do
    <<~TOML
      [project]
      dependencies = ["requests>=2"]
      dynamic = ["optional-dependencies"]

      [project.optional-dependencies]
      test = ["pytest"]

      [tool.poetry.dependencies]
      python = "^3.12"
      requests = "^2.0"
      attrs = [{ version = "^24.0" }]

      [tool.poetry.group.dev.dependencies]
      rspec = "^3.0"

      [[tool.poetry.source]]
      name = "private"
      url = "https://example.com/simple"

      [tool.uv.workspace]
      members = ["packages/*"]
      exclude = ["packages/ignored"]

      [dependency-groups]
      lint = ["ruff"]
    TOML
  end

  it "exposes typed project and Poetry values" do
    expect(document).to be_poetry
    expect(document).to be_pep621
    expect(document).to be_pep735
    expect(document.dynamic_fields).to eq(["optional-dependencies"])
    expect(document.optional_dependency_group?("test")).to be(true)
    expect(document.poetry_dependencies("dependencies")).to eq(
      "python" => ["^3.12"],
      "requests" => ["^2.0"],
      "attrs" => [{ "version" => "^24.0" }]
    )
    expect(document.poetry_groups).to eq(
      "dev" => { "rspec" => ["^3.0"] }
    )
  end

  it "resolves Poetry sources and UV workspace globs" do
    expect(document.poetry_source("private")).to have_attributes(
      name: "private",
      url: "https://example.com/simple"
    )
    expect(document.workspace_globs("members")).to eq(["packages/*"])
    expect(document.workspace_globs("exclude")).to eq(["packages/ignored"])
  end

  describe "#uv_git_tag_sources" do
    let(:content) do
      <<~TOML
        [tool.uv.sources]
        tagged = { git = "https://example.com/tagged.git", tag = "1.2.3" }
        Odd_Key = { git = "https://example.com/odd.git", tag = "4.5.6" }
        branch-only = { git = "https://example.com/branch.git", branch = "main" }
        no-ref = { git = "https://example.com/no-ref.git" }
        path-only = { path = "./local" }
        arrayed = [{ git = "https://example.com/arrayed.git", tag = "7.8.9" }]
        bad-tag = { git = "https://example.com/bad.git", tag = 1.2 }
        bad-git = { git = { url = "https://example.com/bad.git" }, tag = "1.0.0" }
      TOML
    end

    it "returns only the git-and-tag entries, keyed as the author wrote them" do
      expect(document.uv_git_tag_sources).to eq(
        "tagged" => { url: "https://example.com/tagged.git", ref: "1.2.3" },
        "Odd_Key" => { url: "https://example.com/odd.git", ref: "4.5.6" }
      )
    end

    context "without a [tool.uv.sources] table" do
      let(:content) { "[project]\nname = \"x\"\n" }

      it { expect(document.uv_git_tag_sources).to eq({}) }
    end

    # This runs for every PEP 621 manifest, so a table it cannot read has to yield nothing rather
    # than stop every dependency in the repository being updated
    [
      ["an array of tables", "[[tool.uv.sources]]\nname = \"x\"\n"],
      ["a string where the table belongs", "[tool.uv]\nsources = \"nope\"\n"],
      ["a string where tool.uv belongs", "[tool]\nuv = \"nope\"\n"]
    ].each do |shape, toml|
      context "with #{shape}" do
        let(:content) { toml }

        it { expect(document.uv_git_tag_sources).to eq({}) }
      end
    end
  end

  context "with Poetry's reserved PyPI source" do
    let(:content) do
      <<~TOML
        [[tool.poetry.source]]
        name = "pypi"
        priority = "explicit"

        [[tool.poetry.source]]
        name = "private"
        url = "https://example.com/simple"
      TOML
    end

    it "allows the reserved source to omit its URL" do
      expect(document.poetry_source("pypi")).to have_attributes(name: "pypi", url: nil)
      expect(document.poetry_source("private")).to have_attributes(
        name: "private",
        url: "https://example.com/simple"
      )
    end
  end

  it "ignores unknown keys" do
    file.content = "#{content}\n[tool.unknown]\nvalue = 1\n"

    expect(document.poetry_dependencies("dependencies")).to include("requests" => ["^2.0"])
  end

  context "with invalid TOML" do
    let(:content) { "[project\n" }

    it "raises the existing parse error" do
      expect { document }.to raise_error(Dependabot::DependencyFileNotParseable)
    end
  end

  context "with a malformed Poetry dependency value" do
    let(:content) do
      <<~TOML
        [tool.poetry.dependencies]
        requests = 123
      TOML
    end

    it "raises a parse error with the contextual message" do
      expect { document.poetry_dependencies("dependencies") }
        .to raise_error(Dependabot::DependencyFileNotParseable) do |error|
          expect(error.message).to eq("Poetry dependency requests must be a string, object, or array")
          expect(error.file_path).to eq("/pyproject.toml")
        end
    end
  end

  context "with a Poetry dependencies section that is not a table" do
    let(:file) do
      Dependabot::DependencyFile.new(name: "pyproject.toml", content: content, directory: "/backend")
    end
    let(:content) do
      <<~TOML
        [tool.poetry]
        dependencies = ["requests"]
      TOML
    end

    it "raises a parse error for the file" do
      expect { document.poetry_dependencies("dependencies") }
        .to raise_error(Dependabot::DependencyFileNotParseable) do |error|
          expect(error.message).to eq("tool.poetry.dependencies must be an object")
          expect(error.file_path).to eq("/backend/pyproject.toml")
        end
    end
  end

  context "with a Poetry group dependencies section that is not a table" do
    let(:content) do
      <<~TOML
        [tool.poetry.group.dev]
        dependencies = ["pytest"]
      TOML
    end

    it "raises a parse error" do
      expect { document.poetry_groups }
        .to raise_error(Dependabot::DependencyFileNotParseable, "tool.poetry.group.dev.dependencies must be an object")
    end
  end

  context "with malformed workspace globs" do
    let(:content) do
      <<~TOML
        [tool.uv.workspace]
        members = ["packages/*", 1]
      TOML
    end

    it "raises an explicit type error" do
      expect { document.workspace_globs("members") }
        .to raise_error(TypeError, "tool.uv.workspace.members must contain only strings")
    end
  end

  describe "pip resolver fields" do
    let(:content) do
      <<~TOML
        [project]
        dependencies = ["requests==2; python_version >= '3.10'", false, 123, ""]
        [tool.pip]
        constraints = ["nested/../pins.txt", 123, false, "https://example.com/pins.txt", ""]
      TOML
    end

    it "returns only strings without interpreting requirements or paths" do
      expect(document.pip_dependencies).to eq(["requests==2; python_version >= '3.10'", ""])
      expect(document.pip_constraint_paths).to eq(["nested/../pins.txt", "https://example.com/pins.txt", ""])
    end

    context "with a scalar constraint" do
      let(:content) { "[tool.pip]\nconstraints = \"pins.txt\"\n" }

      it "returns one declared path" do
        expect(document.pip_constraint_paths).to eq(["pins.txt"])
        expect(document.pip_dependencies).to eq([])
      end
    end

    [
      "",
      "project = false\ntool = false",
      "[project]\ndependencies = false\n[tool]\npip = 123",
      "[project]\ndependencies = 'not an array'\n[tool.pip]\nconstraints = false"
    ].each do |value|
      context "with unsupported containers #{value.inspect}" do
        let(:content) { value }

        it "retains the pip resolver's empty field results" do
          expect(document.pip_dependencies).to eq([])
          expect(document.pip_constraint_paths).to eq([])
        end
      end
    end

    context "with a malformed project section" do
      let(:content) { "project = false" }

      it "does not weaken the existing metadata reader" do
        expect(document.pip_dependencies).to eq([])
        expect { document.project_metadata }.to raise_error(TypeError, "project must be an object")
      end
    end
  end

  describe "library metadata" do
    let(:content) do
      <<~TOML
        [tool.poetry]
        name = "poetry-project"
        description = "Poetry description"

        [project]
        name = "standard-project"
        description = "Project description"

        [build-system]
        name = "build-project"
        description = "Build description"
      TOML
    end

    it "returns typed metadata for each section" do
      expect(document.poetry_metadata).to have_attributes(
        name: "poetry-project", description: "Poetry description"
      )
      expect(document.project_metadata).to have_attributes(
        name: "standard-project", description: "Project description"
      )
      expect(document.build_system_metadata).to have_attributes(
        name: "build-project", description: "Build description"
      )
    end

    context "with an empty project section" do
      let(:content) { "[project]" }

      it "distinguishes a present section from a missing one" do
        expect(document).to be_project
        expect(document).not_to be_pep621
        expect(document.project_metadata).to have_attributes(name: nil, description: nil)
        expect(document.poetry_metadata).to be_nil
        expect(document.build_system_metadata).to be_nil
      end
    end

    context "without metadata sections" do
      let(:content) { "" }

      it "returns no metadata" do
        expect(document).not_to be_project
        expect(document.poetry_metadata).to be_nil
        expect(document.project_metadata).to be_nil
        expect(document.build_system_metadata).to be_nil
      end
    end

    context "with a non-string name" do
      let(:content) { "[project]\nname = 123" }

      it "raises a contextual error when the metadata is read" do
        expect(document).to be_project
        expect { document.project_metadata }.to raise_error(TypeError, "project.name must be a string")
      end
    end

    context "with a non-table metadata section" do
      let(:content) { "project = 123" }

      it "rejects the malformed section" do
        expect { document.project_metadata }.to raise_error(TypeError, "project must be an object")
      end
    end

    context "with a non-string description" do
      let(:content) do
        <<~TOML
          [tool.poetry]
          name = "valid-project"

          [project]
          description = false
        TOML
      end

      it "validates only the requested metadata section" do
        expect(document.poetry_metadata).to have_attributes(name: "valid-project", description: nil)
        expect { document.project_metadata }
          .to raise_error(TypeError, "project.description must be a string")
      end
    end

    context "with unknown metadata fields" do
      let(:content) { "[project]\nname = \"example\"\nextra = { nested = [1, false] }" }

      it "reads known fields without validating unrelated fields" do
        expect(document.project_metadata).to have_attributes(name: "example", description: nil)
      end
    end
  end

  describe ".from_content" do
    it "parses the same document without a dependency file" do
      expect(described_class.from_content(content).poetry_dependencies("dependencies"))
        .to eq(document.poetry_dependencies("dependencies"))
    end

    it "preserves native TOML syntax errors" do
      expect { described_class.from_content("[project\n") }.to raise_error(TomlRB::ParseError)
    end

    it "preserves native duplicate-key errors" do
      expect { described_class.from_content("[project]\nname = \"one\"\nname = \"two\"") }
        .to raise_error(TomlRB::ValueOverwriteError)
    end
  end

  describe "scratch document mutation" do
    it "writes changed and new Poetry tables back without dropping unrelated data" do
      document.set_poetry_requirement(name: "requests", requirement: "==2.32.0")
      document.add_poetry_dependency(name: "new-package", requirement: "3.0", production: false)
      parsed = TomlRB.parse(document.to_toml)

      expect(parsed.dig("tool", "poetry", "dependencies", "requests")).to eq("==2.32.0")
      expect(parsed.dig("tool", "poetry", "dev-dependencies", "new-package")).to eq("3.0")
      expect(parsed.dig("tool", "uv", "workspace", "members")).to eq(["packages/*"])
      expect(parsed.dig("tool", "poetry", "dependencies", "attrs")).to eq([{ "version" => "^24.0" }])
    end

    it "updates PEP 621 declarations and appends scoped pins using declared group spelling" do
      expect(document.replace_pep621_requirement(name: "requests", requirement: "==2.32.0")).to eq(1)
      document.append_pep621_pins(main: nil, extras: { "TEST" => "certifi==1" }, groups: { "lint" => "attrs==2" })
      parsed = TomlRB.parse(document.to_toml)

      expect(parsed.dig("project", "dependencies")).to eq(["requests==2.32.0"])
      expect(parsed.dig("project", "optional-dependencies")).to eq("test" => ["pytest", "certifi==1"])
      expect(parsed.dig("dependency-groups", "lint")).to eq(["ruff", "attrs==2"])
    end

    context "with an enrichment-only Poetry declaration" do
      let(:content) { super().sub('requests = "^2.0"', 'requests = { source = "private", extras = ["socks"] }') }

      it "keeps enrichment-only entries when pinning but permits resolver target constraints" do
        document.pin_poetry_requirement(name: "requests", requirement: "2.32.0")
        entry = TomlRB.parse(document.to_toml).dig("tool", "poetry", "dependencies", "requests")
        expect(entry).to eq("source" => "private", "extras" => ["socks"])

        document.set_poetry_requirement(name: "requests", requirement: "==2.32.0")
        expect(TomlRB.parse(document.to_toml).dig("tool", "poetry", "dependencies", "requests"))
          .to eq("source" => "private", "extras" => ["socks"], "version" => "==2.32.0")
      end
    end
  end
end
