# typed: false
# frozen_string_literal: true

# Sorbet cannot resolve fixtures and matcher calls in class-scope generated examples.

require "spec_helper"
require "dependabot/dependency_file"
require "dependabot/source"
require "dependabot/dependency"
require "dependabot/go_modules/file_parser"
require "dependabot/go_modules/go_mod_manifest"
require_common_spec "file_parsers/shared_examples_for_file_parsers"

RSpec.describe Dependabot::GoModules::FileParser do
  let(:directory) { "/" }
  let(:project_name) { "simple" }
  let(:repo_contents_path) { build_tmp_repo(project_name) }
  let(:source) do
    Dependabot::Source.new(
      provider: "github",
      repo: "gocardless/bump",
      directory: directory
    )
  end
  let(:go_mod_fixture_name) { "go.mod" }
  let(:go_mod_content) { fixture("go_mods", go_mod_fixture_name) }
  let(:go_mod) do
    Dependabot::DependencyFile.new(
      name: "go.mod",
      content: go_mod_content,
      directory: directory
    )
  end
  let(:files) { [go_mod] }
  let(:parser) { described_class.new(dependency_files: files, source:, repo_contents_path:) }

  after do
    # Reset the environment variable after each test to avoid side effects
    ENV.delete("GOENV")
    ENV.delete("GOPROXY")
    ENV.delete("GOPRIVATE")
    ENV.delete("GONOPROXY")
    ENV.delete("GONOSUMDB")
  end

  it_behaves_like "a dependency file parser"

  it "requires a go.mod to be present" do
    expect do
      described_class.new(dependency_files: [], source: source, repo_contents_path: repo_contents_path)
    end.to raise_error(RuntimeError)
  end

  describe "#initialize" do
    it "configures the Go toolchain with the values from the go.env file" do
      go_env = Dependabot::DependencyFile.new(
        name: "go.env",
        content: "GOPRIVATE=github.com/dependabot-fixtures",
        directory: directory
      )
      described_class.new(dependency_files: [go_mod, go_env], source: source, repo_contents_path: repo_contents_path)
      expect(`go env GOPRIVATE`.strip).to eq("github.com/dependabot-fixtures")
    end

    it "does not set the GOENV environment variable if no go.env file is present" do
      expect(ENV.fetch("GOENV", nil)).to be_nil
    end

    it "sets the GOPROXY environment variable if there are any goproxy_server credentials passed" do
      credentials = [
        Dependabot::Credential.new(
          {
            "type" => "goproxy_server",
            "url" => "https://proxy.example.com"
          }
        )
      ]
      described_class.new(dependency_files: [go_mod], source:, credentials:, repo_contents_path:)
      expect(`go env GOPROXY`.strip).to eq("https://proxy.example.com,direct")
    end

    it "does not set the GOPROXY environment variable if there are no goproxy_server credentials" do
      described_class.new(dependency_files: [go_mod], source: source, repo_contents_path: repo_contents_path)
      expect(`go env GOPROXY`.strip).to eq("https://proxy.golang.org,direct")
    end

    it "does not override the GOPROXY environment variable if it is already set in the go.env file" do
      go_env = Dependabot::DependencyFile.new(
        name: "go.env",
        content: "GOPROXY=https://proxy.example.com",
        directory: directory
      )
      described_class.new(dependency_files: [go_mod, go_env], source: source, repo_contents_path: repo_contents_path)
      expect(`go env GOPROXY`.strip).to eq("https://proxy.example.com")
    end

    it "strips surrounding quotes from values in the go.env file" do
      go_env = Dependabot::DependencyFile.new(
        name: "go.env",
        content: "GOPROXY=\"https://proxy.example.com\"\nGONOPROXY='*.company.com'\n",
        directory: directory
      )
      described_class.new(dependency_files: [go_mod, go_env], source: source, repo_contents_path: repo_contents_path)
      expect(`go env GOPROXY`.strip).to eq("https://proxy.example.com")
      expect(`go env GONOPROXY`.strip).to eq("*.company.com")
    end

    it "strips quotes from go.env values that contain = signs" do
      go_env = Dependabot::DependencyFile.new(
        name: "go.env",
        content: "GOPROXY=\"https://proxy.example.com?token=abc&env=prod\"\n",
        directory: directory
      )
      described_class.new(dependency_files: [go_mod, go_env], source: source, repo_contents_path: repo_contents_path)
      expect(`go env GOPROXY`.strip).to eq("https://proxy.example.com?token=abc&env=prod")
    end

    it "handles go.env files with a mix of quoted and unquoted values" do
      go_env = Dependabot::DependencyFile.new(
        name: "go.env",
        content: "GOPROXY=\"https://proxy.example.com\"\nGONOPROXY=*.company.com\n",
        directory: directory
      )
      described_class.new(dependency_files: [go_mod, go_env], source: source, repo_contents_path: repo_contents_path)
      expect(`go env GOPROXY`.strip).to eq("https://proxy.example.com")
      expect(`go env GONOPROXY`.strip).to eq("*.company.com")
    end

    it "does not set the GOPRIVATE environment variable if a goproxy_server credential is passed" do
      credentials = [
        Dependabot::Credential.new(
          {
            "type" => "goproxy_server",
            "url" => "https://proxy.example.com"
          }
        )
      ]
      described_class.new(
        dependency_files: [go_mod],
        source: source,
        credentials: credentials,
        repo_contents_path: repo_contents_path,
        options: { goprivate: "*" }
      )
      expect(`go env GOPRIVATE`.strip).to be_empty
    end

    it "sets GONOPROXY from the gonoproxy option" do
      described_class.new(
        dependency_files: [go_mod],
        source: source,
        repo_contents_path: repo_contents_path,
        options: { goprivate: "*", gonoproxy: "none" }
      )
      expect(`go env GOPRIVATE`.strip).to eq("*")
      expect(`go env GONOPROXY`.strip).to eq("none")
    end

    it "sets GONOSUMDB from the gonosumdb option" do
      described_class.new(
        dependency_files: [go_mod],
        source: source,
        repo_contents_path: repo_contents_path,
        options: { goprivate: "*", gonosumdb: "*" }
      )
      expect(`go env GOPRIVATE`.strip).to eq("*")
      expect(`go env GONOSUMDB`.strip).to eq("*")
    end

    it "does not set GONOPROXY when the option is omitted" do
      ENV.delete("GONOPROXY")
      described_class.new(
        dependency_files: [go_mod],
        source: source,
        repo_contents_path: repo_contents_path,
        options: { goprivate: "*" }
      )
      expect(ENV.fetch("GONOPROXY", nil)).to be_nil
    end

    it "does not set GONOSUMDB when the option is omitted" do
      ENV.delete("GONOSUMDB")
      described_class.new(
        dependency_files: [go_mod],
        source: source,
        repo_contents_path: repo_contents_path,
        options: { goprivate: "*" }
      )
      expect(ENV.fetch("GONOSUMDB", nil)).to be_nil
    end

    it "does not override GONOPROXY if it is already set in the go.env file" do
      go_env = Dependabot::DependencyFile.new(
        name: "go.env",
        content: "GONOPROXY=*.company.com",
        directory: directory
      )
      described_class.new(
        dependency_files: [go_mod, go_env],
        source: source,
        repo_contents_path: repo_contents_path,
        options: { gonoproxy: "none" }
      )
      expect(`go env GONOPROXY`.strip).to eq("*.company.com")
    end

    it "does not override GONOSUMDB if it is already set in the go.env file" do
      go_env = Dependabot::DependencyFile.new(
        name: "go.env",
        content: "GONOSUMDB=*.company.com",
        directory: directory
      )
      described_class.new(
        dependency_files: [go_mod, go_env],
        source: source,
        repo_contents_path: repo_contents_path,
        options: { gonosumdb: "*" }
      )
      expect(`go env GONOSUMDB`.strip).to eq("*.company.com")
    end

    it "does not set GONOPROXY if GOPRIVATE is set in the go.env file" do
      ENV.delete("GONOPROXY")
      go_env = Dependabot::DependencyFile.new(
        name: "go.env",
        content: "GOPRIVATE=github.com/dependabot-fixtures",
        directory: directory
      )
      described_class.new(
        dependency_files: [go_mod, go_env],
        source: source,
        repo_contents_path: repo_contents_path,
        options: { gonoproxy: "none" }
      )
      expect(ENV.fetch("GONOPROXY", nil)).to be_nil
    end

    it "does not set GONOSUMDB if GOPRIVATE is set in the go.env file" do
      ENV.delete("GONOSUMDB")
      go_env = Dependabot::DependencyFile.new(
        name: "go.env",
        content: "GOPRIVATE=github.com/dependabot-fixtures",
        directory: directory
      )
      described_class.new(
        dependency_files: [go_mod, go_env],
        source: source,
        repo_contents_path: repo_contents_path,
        options: { gonosumdb: "*" }
      )
      expect(ENV.fetch("GONOSUMDB", nil)).to be_nil
    end

    it "does not set GONOPROXY if a goproxy_server credential is passed" do
      ENV.delete("GONOPROXY")
      credentials = [
        Dependabot::Credential.new(
          {
            "type" => "goproxy_server",
            "url" => "https://proxy.example.com"
          }
        )
      ]
      described_class.new(
        dependency_files: [go_mod],
        source: source,
        credentials: credentials,
        repo_contents_path: repo_contents_path,
        options: { gonoproxy: "none" }
      )
      expect(ENV.fetch("GONOPROXY", nil)).to be_nil
    end
  end

  describe "parse" do
    subject(:dependencies) { parser.parse }

    its(:length) { is_expected.to eq(4) }

    context "with tool directives" do
      let(:project_name) { "tool_directives" }
      let(:go_mod_content) do
        fixture("projects", project_name, "go.mod") + <<~MOD
          require example.com/tool v1.0.0 // indirect
          require example.com/imported v1.2.0
          tool example.com/imported/cmd/format
        MOD
      end

      it "exposes the owning module once, using its pinned requirement rather than either package path" do
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_call_original
        expect(dependencies.select(&:top_level?).map(&:name)).to contain_exactly(
          "example.com/tools", "example.com/imported"
        )
        tools = dependencies.find { |dep| dep.name == "example.com/tools" }
        expect(tools.version).to eq("1.0.0")
        expect(tools.requirements).to contain_exactly(
          { file: "go.mod", requirement: "v1.0.0", groups: [],
            source: { type: "default", source: "example.com/tools" } }
        )
        expect(dependencies.find { |dep| dep.name == "example.com/tool" }).not_to be_top_level
        expect(Dependabot::SharedHelpers).not_to have_received(:run_shell_command)
          .with(start_with("go", "list"), any_args)
      end

      context "when the tool's module is replaced" do
        let(:go_mod_content) { super() + "replace example.com/tools => ./local\n" }

        it "does not emit the replaced tool module" do
          expect(dependencies.map(&:name)).not_to include("example.com/tools")
        end
      end
    end

    context "when multiple required modules match tool package paths" do
      let(:project_name) { "ambiguous_tool" }
      let(:go_mod_content) { fixture("projects", project_name, "go.mod") }

      it "uses the actual provider, even if it is the shorter path, and leaves unresolved tools alone" do
        allow(Dependabot.logger).to receive(:warn)
        expect(dependencies.select(&:top_level?).map(&:name)).to contain_exactly("example.com/tools")
        expect(Dependabot.logger).to have_received(:warn).with(%r{example\.com/tools/cmd/missing})
      end

      it "does not guess or abort parsing when the ownership command fails" do
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_call_original
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
          .with(start_with("go", "list"), any_args)
          .and_raise(Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: "lookup failed", error_context: {}))
        allow(Dependabot.logger).to receive(:warn)
        expect(dependencies.reject(&:top_level?).map(&:name)).to contain_exactly(
          "example.com/tools", "example.com/tools/cmd"
        )
        expect(Dependabot.logger).to have_received(:warn).with(%r{/go\.mod})
      end
    end

    describe "top level dependencies" do
      subject(:dependencies) do
        parser.parse.select(&:top_level?)
      end

      its(:length) { is_expected.to eq(2) }

      it "sets the package manager" do
        expect(dependencies.first.package_manager).to eq("go_modules")
      end

      describe "a dependency that uses go modules" do
        subject(:dependency) do
          dependencies.find { |d| d.name == "rsc.io/quote" }
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("rsc.io/quote")
          expect(dependency.version).to eq("1.4.0")
          expect(dependency.requirements).to eq(
            [{
              requirement: "v1.4.0",
              file: "go.mod",
              groups: [],
              source: {
                type: "default",
                source: "rsc.io/quote"
              }
            }]
          )
        end
      end

      describe "a dependency that doesn't use go modules" do
        subject(:dependency) do
          dependencies.find { |d| d.name == "github.com/fatih/Color" }
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("github.com/fatih/Color")
          expect(dependency.version).to eq("1.7.0")
          expect(dependency.requirements).to eq(
            [{
              requirement: "v1.7.0",
              file: "go.mod",
              groups: [],
              source: {
                type: "default",
                source: "github.com/fatih/Color"
              }
            }]
          )
        end
      end

      context "with git dependencies" do
        let(:go_mod_fixture_name) { "git_dependency.mod" }

        describe "a git revision dependency" do
          subject(:dependency) do
            dependencies.find { |d| d.name == "golang.org/x/crypto" }
          end

          it "has the right details" do
            expect(dependency).to be_a(Dependabot::Dependency)
            expect(dependency.name).to eq("golang.org/x/crypto")
            expect(dependency.version)
              .to eq("0.0.0-20180617042118-027cca12c2d6")
            expect(dependency.requirements).to eq(
              [{
                file: "go.mod",
                groups: [],
                requirement: "v0.0.0-20180617042118-027cca12c2d6",
                source: { source: "golang.org/x/crypto", type: "default" }
              }]
            )
          end
        end
      end
    end

    describe "indirect dependencies" do
      subject(:dependencies) do
        parser.parse.reject(&:top_level?)
      end

      its(:length) { is_expected.to eq(2) }

      describe "a dependency that uses go modules" do
        subject(:dependency) do
          dependencies.find { |d| d.name == "github.com/mattn/go-isatty" }
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("github.com/mattn/go-isatty")
          expect(dependency.version).to eq("0.0.4")
          expect(dependency.requirements).to be_empty
        end
      end
    end

    describe "a dependency that is replaced" do
      subject(:dependency) do
        dependencies.find { |d| d.name == "rsc.io/qr" }
      end

      it "is skipped as unsupported" do
        expect(dependency).to be_nil
      end
    end

    describe "a garbage go.mod" do
      let(:go_mod_content) { "not really a go.mod file :-/" }

      it "raises the correct error" do
        expect { parser.parse }
          .to raise_error(Dependabot::DependencyFileNotParseable) do |error|
            expect(error.file_path).to eq("/go.mod")
          end
      end
    end

    describe "a non-existent dependency" do
      let(:go_mod_content) do
        go_mod = fixture("go_mods", go_mod_fixture_name)
        go_mod.sub("rsc.io/quote", "dependabot.com/not-a-repo")
      end

      it "does not raise an error" do
        expect { parser.parse }.not_to raise_error
      end
    end

    describe "a non-existent github.com repository" do
      let(:invalid_repo) { "github.com/dependabot-fixtures/must-never-exist" }
      let(:go_mod_content) do
        go_mod = fixture("go_mods", go_mod_fixture_name)
        go_mod.sub("rsc.io/quote", invalid_repo)
      end

      it "does not raise an error" do
        expect { parser.parse }.not_to raise_error
      end
    end

    describe "a non-existent github.com versioned repository" do
      let(:invalid_repo) { "github.com/dependabot-fixtures/must-never-exist" }
      let(:go_mod_content) do
        go_mod = fixture("go_mods", go_mod_fixture_name)
        go_mod.sub("rsc.io/quote v1.4.0", "#{invalid_repo}/v2 v2.0.0")
      end

      it "does not raise an error" do
        expect { parser.parse }.not_to raise_error
      end
    end

    describe "a non-existent github.com revision" do
      let(:go_mod_content) do
        go_mod = fixture("go_mods", go_mod_fixture_name)
        go_mod.sub("github.com/mattn/go-colorable v0.0.9", "github.com/mattn/go-colorable v0.1234.4321")
      end

      it "does not raise an error" do
        expect { parser.parse }.not_to raise_error
      end
    end

    describe "a non-existing transitive dependency" do
      # go.mod references repo with bad go.mod, a broken transitive dependency
      let(:go_mod_fixture_name) { "parent_module.mod" }

      it "raises the correct error" do
        expect { parser.parse }.not_to raise_error
      end
    end

    describe "a dependency at a non-existent version" do
      let(:go_mod_content) do
        go_mod = fixture("go_mods", go_mod_fixture_name)
        go_mod.sub("rsc.io/quote v1.4.0", "rsc.io/quote v1.321.0")
      end

      it "does not raise an error" do
        expect { parser.parse }.not_to raise_error
      end
    end

    describe "a non-existent dependency with a pseudo-version" do
      let(:go_mod_content) do
        go_mod = fixture("go_mods", go_mod_fixture_name)
        go_mod.sub(
          "rsc.io/quote v1.4.0",
          "github.com/hmarr/404 v0.0.0-20181216014959-b89dc648a159"
        )
      end

      it "does not raise an error" do
        expect { parser.parse }.not_to raise_error
      end
    end

    describe "a non-semver vanity URL that 404s but includes meta tags" do
      subject(:dependency) do
        dependencies.find { |d| d.name == "gonum.org/v1/plot" }
      end

      let(:go_mod_content) do
        go_mod = fixture("go_mods", go_mod_fixture_name)
        go_mod.sub(
          "rsc.io/quote v1.4.0",
          "gonum.org/v1/plot v0.0.0-20181116082555-59819fff2fb9"
        )
      end

      it "has the right details" do
        expect(dependency).to be_a(Dependabot::Dependency)
        expect(dependency.name).to eq("gonum.org/v1/plot")
      end
    end

    describe "a v2+ dependency without the major version in the path" do
      let(:go_mod_content) do
        go_mod = fixture("go_mods", go_mod_fixture_name)
        go_mod.sub("rsc.io/quote v1.4.0", "rsc.io/quote v2.0.0")
      end

      it "raises the correct error" do
        expect { parser.parse }
          .to raise_error(Dependabot::DependencyFileNotParseable) do |error|
            expect(error.file_path).to eq("/go.mod")
            expect(error.message).to include("v0 or v1")
          end
      end
    end

    describe "path comments in a parsed context" do
      let(:go_mod_content) do
        <<~GOMOD
          module example.com/root

          go 1.21

          require example.com/shared v0.0.0
          // Keep ../external for local development.
          replace example.com/shared => ../external
        GOMOD
      end

      it "resolves metadata and restores the original replacement and comment" do
        expect(parser.run_in_parsed_context("go list -m all")).to include("example.com/shared")
        content = File.read(File.join(repo_contents_path, "go.mod"))
        expect(content).to include("// Keep ../external for local development.", "=> ../external")
        expect(content).not_to include("dependabot-replacements-")
      end
    end

    describe "a dependency replaced by a local override" do
      subject(:dependency) do
        dependencies.find { |d| d.name == "rsc.io/qr" }
      end

      let(:go_mod_content) do
        go_mod = fixture("go_mods", go_mod_fixture_name)
        go_mod.sub("=> github.com/rsc/qr v0.2.0", "=> ./foo/bar/baz")
      end

      it "is skipped as unsupported" do
        expect(dependency).to be_nil
      end
    end

    describe "without any dependencies" do
      subject(:dependencies) do
        parser.parse
      end

      let(:go_mod_content) do
        fixture("projects", "no_dependencies", "go.mod")
      end

      its(:length) { is_expected.to eq(0) }
    end

    context "with typed command output" do
      let(:command_status) { instance_double(Process::Status, success?: true) }
      let(:required) { { "Path" => "example.com/module", "Version" => "v1.2.3" } }
      let(:manifest_json) { JSON.generate("Require" => [required]) }

      before do
        allow(Open3).to receive(:capture3).and_call_original
        allow(Open3).to receive(:capture3)
          .with("go mod edit -json").and_return([manifest_json, "", command_status])
      end

      it "preserves dependency details from the command" do
        expect(dependencies.first).to have_attributes(name: "example.com/module", version: "1.2.3")
        expect(dependencies.first.requirements.first).to have_attributes(requirement: "v1.2.3", file: "go.mod")
      end

      context "when the original manifest contains a malformed later entry" do
        let(:manifest_json) { JSON.generate("Require" => [required, nil]) }

        it "does not return a partially parsed dependency list" do
          expect { dependencies }.to raise_error(
            Dependabot::GoModules::GoModManifest::InvalidOutput,
            "go mod edit -json for /go.mod: Require[1] must be an object"
          )
        end
      end

      context "when go mod edit returns malformed JSON" do
        let(:manifest_json) { '{"do-not-echo-this":' }

        it "reports the original manifest path" do
          expect { dependencies }.to raise_error(
            Dependabot::GoModules::GoModManifest::InvalidOutput,
            "go mod edit -json for /go.mod: result must be valid JSON"
          )
        end
      end

      context "when a matching replacement precedes malformed data" do
        let(:manifest_json) do
          JSON.generate(
            "Require" => [required],
            "Replace" => [{ "Old" => { "Path" => required.fetch("Path") }, "New" => { "Path" => "../local" } }, nil]
          )
        end

        it "does not hide the later replacement behind a match" do
          expect { dependencies }.to raise_error(
            Dependabot::GoModules::GoModManifest::InvalidOutput,
            "go mod edit -json for /go.mod: Replace[1] must be an object"
          )
        end
      end

      [nil, "v1.2.3", "v9.0.0", ""].each do |old_version|
        context "with replacement version #{old_version.inspect}" do
          let(:manifest_json) do
            JSON.generate(
              "Require" => [required],
              "Replace" => [{
                "Old" => { "Path" => required.fetch("Path"), "Version" => old_version },
                "New" => { "Path" => "example.com/replacement", "Version" => "v1.0.0" }
              }]
            )
          end

          it "skips only replacements for this dependency version" do
            expected_names = old_version.nil? || old_version == "v1.2.3" ? [] : ["example.com/module"]
            expect(dependencies.map(&:name)).to eq(expected_names)
          end
        end
      end
    end

    context "when using a monorepo" do
      let(:project_name) { "monorepo" }
      let(:go_mod_content) { fixture("projects", project_name, "go.mod") }

      it "parses root file" do
        expect(dependencies.map(&:name))
          .to eq(
            %w(
              rsc.io/qr
            )
          )
      end

      context "when there is a nested file" do
        let(:directory) { "/cmd" }
        let(:go_mod_content) { fixture("projects", project_name, "cmd", "go.mod") }

        it "parses nested file" do
          expect(dependencies.map(&:name))
            .to eq(
              %w(
                rsc.io/qr
              )
            )
        end
      end
    end

    context "when using a dependency without hostname" do
      let(:project_name) { "unrecognized_import" }
      let(:go_mod_content) { fixture("projects", project_name, "go.mod") }

      it "parses ignores invalid dependency" do
        expect(dependencies.map(&:name)).to eq([])
      end
    end
  end

  context "with a go.work workspace" do
    let(:project_name) { "workspace" }
    let(:go_work) do
      Dependabot::DependencyFile.new(
        name: "go.work",
        content: fixture("projects", project_name, "go.work"),
        directory: directory
      )
    end
    let(:go_mod) do
      Dependabot::DependencyFile.new(
        name: "go.mod",
        content: fixture("projects", project_name, "go.mod"),
        directory: directory
      )
    end
    let(:libs_go_mod) do
      Dependabot::DependencyFile.new(
        name: "libs/go.mod",
        content: fixture("projects", project_name, "libs", "go.mod"),
        directory: directory
      )
    end
    let(:services_go_mod) do
      Dependabot::DependencyFile.new(
        name: "services/go.mod",
        content: fixture("projects", project_name, "services", "go.mod"),
        directory: directory
      )
    end
    let(:files) { [go_work, go_mod, libs_go_mod, services_go_mod] }
    let(:parser) do
      described_class.new(dependency_files: files, source: source, repo_contents_path: repo_contents_path)
    end

    describe "parse" do
      subject(:dependencies) { parser.parse }

      it "parses dependencies from all workspace modules" do
        dep_names = dependencies.map(&:name)
        expect(dep_names).to include("github.com/fatih/color")
        expect(dep_names).to include("rsc.io/quote")
        expect(dep_names).to include("golang.org/x/tools")
      end

      it "deduplicates shared dependencies across modules" do
        color_deps = dependencies.select { |d| d.name == "github.com/fatih/color" }
        expect(color_deps.length).to eq(1)
      end

      it "preserves requirement file provenance for shared deps" do
        color_dep = dependencies.find { |d| d.name == "github.com/fatih/color" }
        req_files = color_dep.requirements.map { |r| r[:file] }
        expect(req_files).to include("go.mod")
      end

      it "identifies top-level dependencies correctly" do
        top_level = dependencies.select(&:top_level?)
        top_level_names = top_level.map(&:name)
        expect(top_level_names).to include("github.com/fatih/color")
        expect(top_level_names).to include("rsc.io/quote")
        expect(top_level_names).to include("golang.org/x/tools")
      end

      context "when a workspace module returns malformed output" do
        before do
          status = instance_double(Process::Status, success?: true)
          allow(Open3).to receive(:capture3).and_call_original
          allow(Open3).to receive(:capture3)
            .with("go mod edit -json").and_return(['{"Require":[]}', "", status], ['{"Require":[null]}', "", status])
        end

        it "identifies the workspace manifest rather than the temporary path" do
          expect { dependencies }.to raise_error(
            Dependabot::GoModules::GoModManifest::InvalidOutput,
            "go mod edit -json for /libs/go.mod: Require[0] must be an object"
          )
        end
      end
    end
  end

  context "with a go.work workspace (no root module)" do
    let(:project_name) { "workspace_no_root_mod" }
    let(:go_work) do
      Dependabot::DependencyFile.new(
        name: "go.work",
        content: fixture("projects", project_name, "go.work"),
        directory: directory
      )
    end
    let(:api_go_mod) do
      Dependabot::DependencyFile.new(
        name: "api/go.mod",
        content: fixture("projects", project_name, "api", "go.mod"),
        directory: directory
      )
    end
    let(:worker_go_mod) do
      Dependabot::DependencyFile.new(
        name: "worker/go.mod",
        content: fixture("projects", project_name, "worker", "go.mod"),
        directory: directory
      )
    end
    let(:files) { [go_work, api_go_mod, worker_go_mod] }
    let(:parser) do
      described_class.new(dependency_files: files, source: source, repo_contents_path: repo_contents_path)
    end

    describe "parse" do
      subject(:dependencies) { parser.parse }

      it "parses dependencies from all sub-modules" do
        dep_names = dependencies.map(&:name)
        expect(dep_names).to include("rsc.io/quote")
        expect(dep_names).to include("golang.org/x/tools")
      end

      it "does not require a root go.mod" do
        expect { parser.parse }.not_to raise_error
      end

      context "when only one member declares tools" do
        let(:api_go_mod) do
          content = fixture("projects", "tool_directives", "go.mod") + <<~MOD
            require example.com/worker v1.0.0 // indirect
            tool example.com/worker/cmd/check
          MOD
          Dependabot::DependencyFile.new(name: "api/go.mod", content: content)
        end
        let(:worker_go_mod) do
          Dependabot::DependencyFile.new(name: "worker/go.mod", content: <<~MOD)
            module example.com/worker
            go 1.24
            require example.com/tools v1.0.0 // indirect
          MOD
        end

        it "promotes the external owner only in the declaring member, never a workspace-local tool" do
          expect(dependencies.select(&:top_level?).map(&:name)).to contain_exactly("example.com/tools")
          tools = dependencies.find { |dep| dep.name == "example.com/tools" }
          expect(tools.requirements.map(&:file)).to contain_exactly("api/go.mod")
        end

        context "when the workspace overrides the tool provider" do
          let(:go_work) do
            Dependabot::DependencyFile.new(
              name: "go.work",
              content: "#{super().content}\nreplace example.com/tools v1.0.0 => ./fork\n"
            )
          end

          before do
            allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_call_original
            allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
              .with(start_with("go", "list"), any_args)
              .and_return(
                "example.com/tools example.com/tools false\nexample.com/tools/cmd/generate example.com/tools false\n"
              )
          end

          it "leaves the overridden requirement indirect" do
            expect(dependencies.find { |dep| dep.name == "example.com/tools" }).not_to be_top_level
          end
        end
      end
    end
  end

  describe "#sanitize_go_env_content" do
    subject(:parser) do
      described_class.new(dependency_files: [go_mod], source: source, repo_contents_path: repo_contents_path)
    end

    it "strips double quotes from values" do
      expect(parser.send(:sanitize_go_env_content, "GOPROXY=\"https://proxy.example.com\"\n"))
        .to eq("GOPROXY=https://proxy.example.com\n")
    end

    it "strips single quotes from values" do
      expect(parser.send(:sanitize_go_env_content, "GONOPROXY='*.company.com'\n"))
        .to eq("GONOPROXY=*.company.com\n")
    end

    it "does not modify unquoted values" do
      content = "GOPROXY=https://proxy.example.com\n"
      expect(parser.send(:sanitize_go_env_content, content)).to eq(content)
    end

    it "does not strip mismatched quotes" do
      content = "GOPROXY=\"https://proxy.example.com'\n"
      expect(parser.send(:sanitize_go_env_content, content)).to eq(content)
    end

    it "preserves blank lines" do
      content = "GOPROXY=https://proxy.example.com\n\nGONOPROXY=*.company.com\n"
      expect(parser.send(:sanitize_go_env_content, content)).to eq(content)
    end

    it "preserves = signs inside quoted values" do
      expect(parser.send(:sanitize_go_env_content, "GOPROXY=\"https://proxy.example.com?token=abc\"\n"))
        .to eq("GOPROXY=https://proxy.example.com?token=abc\n")
    end
  end

  describe "#ecosystem" do
    subject(:ecosystem) { parser.ecosystem }

    it "has the correct name" do
      expect(ecosystem.name).to eq "go"
    end

    describe "#package_manager" do
      subject(:package_manager) { ecosystem.package_manager }

      it "returns the correct package manager" do
        expect(package_manager.name).to eq "go_modules"
        expect(package_manager.requirement).to be_nil
        expect(package_manager.version.to_s).to eq "1.27.0"
      end
    end

    describe "#language" do
      subject(:language) { ecosystem.language }

      it "returns the correct language" do
        expect(language.name).to eq "go"
        expect(language.requirement).to be_nil
        expect(language.version.to_s).to eq "1.12"
      end
    end
  end
end
