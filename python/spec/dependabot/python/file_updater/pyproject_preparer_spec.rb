# typed: false
# Sorbet cannot resolve the child-context dependencies fixture. https://srb.help/7003
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/python/file_updater/pyproject_preparer"

RSpec.describe Dependabot::Python::FileUpdater::PyprojectPreparer do
  let(:preparer) do
    described_class.new(
      pyproject_content: pyproject_content,
      lockfile: lockfile
    )
  end
  let(:lockfile) { nil }
  let(:pyproject_content) { fixture("pyproject_files", pyproject_fixture_name) }
  let(:pyproject_fixture_name) { "basic_poetry_dependencies.toml" }

  describe "#add_auth_env_vars" do
    it "adds auth env vars when a token is present" do
      preparer = described_class.new(
        pyproject_content: fixture("pyproject_files", "private_source.toml"),
        lockfile: nil
      )
      preparer.add_auth_env_vars(
        [
          {
            "index-url" => "https://some.internal.registry.com/pypi/",
            "token" => "hello:world"
          }
        ]
      )
      expect(ENV.delete("POETRY_HTTP_BASIC_CUSTOM_SOURCE_1_USERNAME")).to eq("hello")
      expect(ENV.delete("POETRY_HTTP_BASIC_CUSTOM_SOURCE_1_PASSWORD")).to eq("world")
    end

    it "has no effect when a token is not present" do
      preparer = described_class.new(
        pyproject_content: fixture("pyproject_files", "private_source.toml"),
        lockfile: nil
      )
      preparer.add_auth_env_vars(
        [
          {
            "index-url" => "https://some.internal.registry.com/pypi/"
          }
        ]
      )
      expect(ENV.delete("POETRY_HTTP_BASIC_CUSTOM_SOURCE_1_USERNAME")).to be_nil
      expect(ENV.delete("POETRY_HTTP_BASIC_CUSTOM_SOURCE_1_PASSWORD")).to be_nil
    end

    it "doesn't break when there are no private sources" do
      preparer = described_class.new(
        pyproject_content: pyproject_content,
        lockfile: nil
      )
      expect { preparer.add_auth_env_vars(nil) }.not_to raise_error
    end

    it "doesn't break when there are private sources but no credentials" do
      preparer = described_class.new(
        pyproject_content: fixture("pyproject_files", "private_source.toml"),
        lockfile: nil
      )
      expect { preparer.add_auth_env_vars(nil) }.not_to raise_error
    end

    it "parses all consumed source fields before changing the environment" do
      preparer = described_class.new(
        pyproject_content: <<~TOML
          [[tool.poetry.source]]
          name = "valid"
          url = "https://example.com/one"
          [[tool.poetry.source]]
          name = 123
          url = "https://example.com/two"
        TOML
      )
      credentials = %w(one two).map do |name|
        Dependabot::Credential.new("index-url" => "https://example.com/#{name}", "token" => "user:password")
      end

      expect { preparer.add_auth_env_vars(credentials) }
        .to raise_error(Dependabot::DependencyFileNotParseable, /source.*name/)
      expect(ENV.fetch("POETRY_HTTP_BASIC_VALID_USERNAME", nil)).to be_nil
      expect(ENV.fetch("POETRY_HTTP_BASIC_VALID_PASSWORD", nil)).to be_nil
    ensure
      ENV.delete("POETRY_HTTP_BASIC_VALID_USERNAME")
      ENV.delete("POETRY_HTTP_BASIC_VALID_PASSWORD")
    end

    it "raises a parse error when the Poetry sources are a table instead of an array" do
      preparer = described_class.new(
        pyproject_content: <<~TOML
          [tool.poetry.source]
          name = "private"
          url = "https://example.com/simple"
        TOML
      )
      credentials = [Dependabot::Credential.new("index-url" => "https://example.com/simple", "token" => "user:pass")]

      expect { preparer.add_auth_env_vars(credentials) }
        .to raise_error(Dependabot::DependencyFileNotParseable, "tool.poetry.source must be an array")
    end
  end

  describe "#update_python_requirement" do
    context "with a Poetry Python constraint containing alternatives" do
      let(:pyproject_content) do
        <<~TOML
          [tool.poetry.dependencies]
          python = "3.12.16 || 3.13.18"
        TOML
      end

      it "preserves the constraint when the Python version satisfies the first alternative" do
        expect(preparer.update_python_requirement("3.12.16")).to include('python = "3.12.16 || 3.13.18"')
      end

      it "preserves the constraint when the Python version satisfies the second alternative" do
        expect(preparer.update_python_requirement("3.13.18")).to include('python = "3.12.16 || 3.13.18"')
      end

      it "uses a temporary constraint when the Python version satisfies neither alternative" do
        expect(preparer.update_python_requirement("3.13.17")).to include('python = "~3.13.17"')
      end
    end

    context "with an empty Poetry Python constraint" do
      let(:pyproject_content) do
        <<~TOML
          [tool.poetry.dependencies]
          python = ""
        TOML
      end

      it "preserves the constraint" do
        expect(preparer.update_python_requirement("3.13.17")).to include('python = ""')
      end
    end

    context "with a Poetry Python constraint written as an array" do
      let(:pyproject_content) do
        <<~TOML
          [tool.poetry.dependencies]
          python = ["3.10.*", "3.11.*"]
        TOML
      end

      it "raises a parse error" do
        expect { preparer.update_python_requirement("3.11.9") }
          .to raise_error(
            Dependabot::DependencyFileNotParseable,
            "tool.poetry.dependencies.python must be a string"
          )
      end
    end
  end

  describe "#sanitize" do
    subject(:sanitized_content) { preparer.sanitize }

    context "with a pyproject that doesn't need sanitizing" do
      it { is_expected.to eq(pyproject_content) }
    end

    context "with a pyproject that has a {{ name }} variable" do
      let(:pyproject_content) do
        fixture("pyproject_files", "needs_sanitization.toml")
      end

      it "replaces the {{ name }} variable" do
        expect(sanitized_content).to include('name = "something"')
      end

      it "replaces the # symbol" do
        expect(sanitized_content).to include("Various {small} python projects.")
      end
    end
  end

  describe "#freeze_top_level_dependencies_except" do
    subject(:freeze_top_level_dependencies_except) do
      preparer.freeze_top_level_dependencies_except(dependencies)
    end

    let(:lockfile) do
      Dependabot::DependencyFile.new(
        name: "poetry.lock",
        content: poetry_lock_body
      )
    end
    let(:poetry_lock_body) do
      fixture("poetry_locks", poetry_lock_fixture_name)
    end
    let(:poetry_lock_fixture_name) { "poetry.lock" }

    context "with no dependencies to except" do
      let(:dependencies) { [] }

      it { is_expected.to include("geopy = \"1.14.0\"\n") }
      it { is_expected.to include("hypothesis = \"3.57.0\"\n") }
      it { is_expected.to include("python = \"^3.6 || ^3.7\"\n") }

      context "with extras" do
        let(:pyproject_fixture_name) { "extras.toml" }
        let(:poetry_lock_fixture_name) { "extras.lock" }

        it "preserves details of the extras" do
          expect(freeze_top_level_dependencies_except).to include(
            "[tool.poetry.dependencies.celery]\n" \
            "extras = [\"redis\"]\n" \
            "version = \"4.3.0\"\n"
          )
        end
      end
    end

    context "with a dependency to except" do
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "geopy",
            version: "1.14.0",
            package_manager: "pip",
            requirements: []
          )
        ]
      end

      it { is_expected.to include("geopy = \"^1.13\"\n") }
    end

    context "with a multiple constraint dependency" do
      let(:dependencies) { [] }

      let(:poetry_lock_fixture_name) { "multiple_constraint_dependency.lock" }
      let(:pyproject_fixture_name) { "multiple_constraint_dependency.toml" }

      it { is_expected.to include("pytest = \"3.7.4\"\n") }

      it "does not touch multiple constraint deps" do
        expect(freeze_top_level_dependencies_except).not_to include("numpy = \"1.21.6\"")
      end
    end

    context "with directory dependency" do
      let(:dependencies) { [] }

      let(:poetry_lock_fixture_name) { "dir_dependency.lock" }
      let(:pyproject_fixture_name) { "dir_dependency.toml" }

      it { is_expected.to include("pytest = \"3.7.4\"\n") }

      it "does not include the version for path deps" do
        expect(freeze_top_level_dependencies_except).not_to include(
          "path = \"../toml\"\n" \
          "version = \"0.10.0\"\n"
        )
        expect(freeze_top_level_dependencies_except).to include(
          "path = \"../toml\"\n"
        )
      end
    end

    context "with file dependency" do
      let(:dependencies) { [] }

      let(:poetry_lock_fixture_name) { "file_dependency.lock" }
      let(:pyproject_fixture_name) { "file_dependency.toml" }

      it { is_expected.to include("pytest = \"3.7.4\"\n") }

      it "does not include the version for path deps" do
        expect(freeze_top_level_dependencies_except).not_to include(
          "path = \"toml-8.2.54.tar.gz\"\n" \
          "version = \"8.2.54\"\n"
        )
        expect(freeze_top_level_dependencies_except).to include(
          "path = \"toml-8.2.54.tar.gz\"\n"
        )
      end
    end

    context "with url dependency" do
      let(:dependencies) { [] }

      let(:poetry_lock_fixture_name) { "url_dependency.lock" }
      let(:pyproject_fixture_name) { "url_dependency.toml" }

      it { is_expected.to include("pytest = \"6.2.4\"\n") }

      it "does not include the version for url deps" do
        expect(freeze_top_level_dependencies_except).not_to include(
          "url = \"https://github.com/uiri/toml/archive/refs/tags/0.10.2.tar.gz\"\n" \
          "version = \"0.10.2\"\n"
        )
        expect(freeze_top_level_dependencies_except).to include(
          "url = \"https://github.com/uiri/toml/archive/refs/tags/0.10.2.tar.gz\"\n"
        )
      end
    end

    context "with a git dependency in a subdirectory" do
      let(:dependencies) { [] }

      let(:poetry_lock_fixture_name) { "git_dependency_in_a_subdirectory.lock" }
      let(:pyproject_fixture_name) { "git_dependency_in_a_subdirectory.toml" }

      it { is_expected.to include("subdirectory = \"python\"\n") }
    end

    context "with a git dependency that has extras" do
      let(:dependencies) { [] }

      let(:poetry_lock_fixture_name) { "git_dependency_with_extras.lock" }
      let(:pyproject_fixture_name) { "git_dependency_with_extras.toml" }

      it "preserves extras on the git dependency" do
        result = freeze_top_level_dependencies_except
        parsed = TomlRB.parse(result)
        onetl_dep = parsed.dig("tool", "poetry", "dependencies", "onetl")
        expect(onetl_dep).to be_a(Hash)
        expect(onetl_dep["extras"]).to eq(%w(ftp s3))
        expect(onetl_dep["git"]).to eq("https://github.com/example/onetl.git")
        expect(onetl_dep["rev"]).to eq("v1.0.0")
      end
    end

    context "with PEP 621 project.dependencies" do
      let(:dependencies) { [] }
      let(:pyproject_fixture_name) { "pep621_hybrid_version_in_both.toml" }
      let(:poetry_lock_fixture_name) { "caret_version.lock" }

      it "freezes PEP 621 dependencies to their locked versions" do
        result = freeze_top_level_dependencies_except
        parsed = TomlRB.parse(result)
        project_deps = parsed.dig("project", "dependencies")
        requests_dep = project_deps.find { |d| d.start_with?("requests") }
        expect(requests_dep).to eq("requests==1.2.3")
      end

      it "also freezes tool.poetry.dependencies" do
        result = freeze_top_level_dependencies_except
        parsed = TomlRB.parse(result)
        poetry_req = parsed.dig("tool", "poetry", "dependencies", "requests")
        expect(poetry_req["version"]).to eq("1.2.3")
      end

      context "when excluding a dependency" do
        let(:dependencies) do
          [
            Dependabot::Dependency.new(
              name: "requests",
              version: "2.19.1",
              package_manager: "pip",
              requirements: []
            )
          ]
        end

        it "does not freeze the excluded PEP 621 dependency" do
          result = freeze_top_level_dependencies_except
          parsed = TomlRB.parse(result)
          project_deps = parsed.dig("project", "dependencies")
          requests_dep = project_deps.find { |d| d.start_with?("requests") }
          expect(requests_dep).to eq("requests>=2.13.0")
        end
      end
    end

    context "with a locked PEP 621 only project using the Poetry build backend" do
      let(:dependencies) { [] }
      let(:pyproject_fixture_name) { "poetry_v2_pep621_only.toml" }
      let(:poetry_lock_fixture_name) { "poetry_v2_pep621_only.lock" }

      it "freezes PEP 621 dependencies to their locked versions" do
        project_deps = TomlRB.parse(freeze_top_level_dependencies_except).dig("project", "dependencies")
        expect(project_deps).to all(include("=="))
      end

      context "when a dependency is locked at several versions" do
        let(:poetry_lock_body) do
          lock = super()
          requests_block = lock[/\[\[package\]\]\nname = "requests".*?(?=\n\[\[package\]\])/m]
          "#{lock}\n#{requests_block.sub('version = "2.31.0"', 'version = "2.0.0"')}\n"
        end

        it "leaves it unfrozen rather than picking one version for every declaration" do
          project_deps = TomlRB.parse(freeze_top_level_dependencies_except).dig("project", "dependencies")

          expect(project_deps).to include("requests>=2.28.0,<3.0")
          expect(project_deps).to include(a_string_starting_with("urllib3=="))
        end
      end

      context "when the build backend is not Poetry" do
        let(:pyproject_content) do
          super().sub("poetry.core.masonry.api", "setuptools.build_meta")
        end

        it "leaves the content untouched" do
          expect(freeze_top_level_dependencies_except).to eq(pyproject_content)
        end
      end
    end

    context "with PEP 621 dependencies containing direct references" do
      let(:dependencies) { [] }
      let(:pyproject_fixture_name) { "pep621_hybrid_direct_ref.toml" }
      let(:poetry_lock_fixture_name) { "caret_version.lock" }

      it "preserves direct references unchanged" do
        result = freeze_top_level_dependencies_except
        parsed = TomlRB.parse(result)
        project_deps = parsed.dig("project", "dependencies")
        git_dep = project_deps.find { |d| d.include?("ffmpeg-python") }
        expect(git_dep).to eq("ffmpeg-python @ git+https://github.com/example/ffmpeg-python")
      end

      it "still freezes normal version-specifier dependencies" do
        result = freeze_top_level_dependencies_except
        parsed = TomlRB.parse(result)
        project_deps = parsed.dig("project", "dependencies")
        requests_dep = project_deps.find { |d| d.start_with?("requests") }
        expect(requests_dep).to eq("requests==1.2.3")
      end
    end

    context "with PEP 621 dependencies containing environment markers" do
      let(:dependencies) { [] }
      let(:pyproject_fixture_name) { "pep621_hybrid_with_markers.toml" }
      let(:poetry_lock_fixture_name) { "caret_version.lock" }

      it "freezes the version while preserving markers" do
        result = freeze_top_level_dependencies_except
        parsed = TomlRB.parse(result)
        project_deps = parsed.dig("project", "dependencies")
        requests_dep = project_deps.find { |d| d.start_with?("requests") }
        expect(requests_dep).to eq("requests==1.2.3 ; python_version >= '3.7'")
      end
    end

    context "with PEP 621 project.optional-dependencies" do
      let(:dependencies) { [] }
      let(:pyproject_fixture_name) { "pep621_hybrid_optional_deps.toml" }
      let(:poetry_lock_fixture_name) { "caret_version.lock" }

      it "freezes optional dependencies to their locked versions" do
        result = freeze_top_level_dependencies_except
        parsed = TomlRB.parse(result)
        opt_deps = parsed.dig("project", "optional-dependencies", "networking")
        requests_dep = opt_deps.find { |d| d.start_with?("requests") }
        expect(requests_dep).to eq("requests==1.2.3")
      end

      context "when excluding a dependency" do
        let(:dependencies) do
          [
            Dependabot::Dependency.new(
              name: "requests",
              version: "2.19.1",
              package_manager: "pip",
              requirements: []
            )
          ]
        end

        it "does not freeze the excluded optional dependency" do
          result = freeze_top_level_dependencies_except
          parsed = TomlRB.parse(result)
          opt_deps = parsed.dig("project", "optional-dependencies", "networking")
          requests_dep = opt_deps.find { |d| d.start_with?("requests") }
          expect(requests_dep).to eq("requests>=2.13.0")
        end
      end
    end
  end
end
