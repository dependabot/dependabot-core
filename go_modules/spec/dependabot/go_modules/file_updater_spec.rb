# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/go_modules/file_parser"
require "dependabot/go_modules/file_updater"
require "dependabot/go_modules/update_checker"
require "dependabot/shared_helpers"
require_common_spec "file_updaters/shared_examples_for_file_updaters"

RSpec.describe Dependabot::GoModules::FileUpdater do
  let(:previous_requirements) do
    [{
      file: "go.mod",
      requirement: dependency_previous_version,
      groups: [],
      source: {
        type: "default",
        source: "rsc.io/quote"
      }
    }]
  end
  let(:requirements) do
    [{
      file: "go.mod",
      requirement: dependency_version,
      groups: [],
      source: {
        type: "default",
        source: "rsc.io/quote"
      }
    }]
  end
  let(:dependency_previous_version) { "v1.5.1" }
  let(:dependency_version) { "v1.5.2" }
  let(:dependency_name) { "rsc.io/quote" }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: dependency_version,
      requirements: requirements,
      previous_version: dependency_previous_version,
      previous_requirements: previous_requirements,
      package_manager: "go_modules"
    )
  end
  let(:go_sum_body) { fixture("projects", project_name, "go.sum") }
  let(:go_sum) do
    Dependabot::DependencyFile.new(name: "go.sum", content: go_sum_body)
  end
  let(:go_mod_body) { fixture("projects", project_name, "go.mod") }
  let(:go_mod) do
    Dependabot::DependencyFile.new(name: "go.mod", content: go_mod_body)
  end
  let(:credentials) { [] }
  let(:repo_contents_path) { build_tmp_repo(project_name) }
  let(:project_name) { "go_sum" }
  let(:files) { [go_mod, go_sum] }
  let(:updater) do
    described_class.new(
      dependency_files: files,
      dependencies: [dependency],
      credentials: credentials,
      repo_contents_path: repo_contents_path
    )
  end

  it_behaves_like "a dependency file updater"

  context "with declared Go tools" do
    let(:project_name) { "tool_directives" }
    let(:go_sum_body) { "" }
    let(:repo_contents_path) { write_tmp_repo(files) }
    let(:dependency) do
      parser = Dependabot::GoModules::FileParser.new(dependency_files: files, repo_contents_path: repo_contents_path)
      owner = parser.parse.select(&:top_level?).fetch(0)
      Dependabot::GoModules::UpdateChecker.new(dependency: owner, dependency_files: files, credentials: [])
                                          .updated_dependencies(requirements_to_unlock: :own).fetch(0)
    end

    around do |example|
      original_env = ENV.to_h
      Dir.mktmpdir do |dir|
        ENV.update(
          "GOPROXY" => "file://#{dir}",
          "GOSUMDB" => "off",
          "GONOPROXY" => "none",
          "GOMODCACHE" => "#{dir}/cache",
          "GOFLAGS" => "-modcacherw"
        )
        example.run
      ensure
        ENV.replace(original_env)
      end
    end

    before do
      mod = "module example.com/tools\n\ngo 1.24\n"
      source = "package main\nfunc main() {}\n"
      provider = write_tmp_repo(
        [
          Dependabot::DependencyFile.new(name: "go.mod", content: mod),
          Dependabot::DependencyFile.new(name: "main.go", content: source),
          Dependabot::DependencyFile.new(name: "cmd/generate/main.go", content: source),
          Dependabot::DependencyFile.new(name: "lib/lib.go", content: "package lib\n")
        ]
      )
      versions = %w(v1.0.0 v1.1.0)
      version_dir = File.join(ENV.fetch("GOPROXY").delete_prefix("file://"), "example.com/tools/@v")
      FileUtils.mkdir_p(version_dir)
      File.write("#{version_dir}/list", versions.join("\n") + "\n")
      versions.each do |version|
        File.write("#{version_dir}/#{version}.info", JSON.generate(Version: version, Time: "2025-01-01T00:00:00Z"))
        File.write("#{version_dir}/#{version}.mod", mod)
        Dependabot::SharedHelpers.run_shell_command(
          ["git", "-C", provider, "archive", "--format=zip", "--prefix=example.com/tools@#{version}/",
           "--output=#{version_dir}/#{version}.zip", "HEAD"]
        )
      end
    end

    it "updates the tool-only module and checksums without rewriting the declared packages" do
      updated = updater.updated_dependency_files.to_h { |file| [file.name, file.content] }
      expect(updated.fetch("go.mod")).to eq(go_mod_body.sub("v1.0.0", "v1.1.0"))
      expect(updated.fetch("go.sum")).to include("example.com/tools v1.1.0 h1:")
    end

    context "with a workspace without a root module" do
      let(:files) do
        app_mod = "module example.com/app\n\ngo 1.24\n\nrequire example.com/tools v1.0.0\n"
        app_code = "package app\nimport _ \"example.com/tools/lib\"\n"
        [
          Dependabot::DependencyFile.new(name: "go.work", content: "go 1.24\nuse (\n ./tools\n ./app\n)\n"),
          Dependabot::DependencyFile.new(name: "tools/go.mod", content: go_mod_body),
          Dependabot::DependencyFile.new(name: "tools/go.sum", content: ""),
          Dependabot::DependencyFile.new(name: "app/go.mod", content: app_mod),
          Dependabot::DependencyFile.new(name: "app/main.go", content: app_code)
        ]
      end

      it "updates the declaring member and the ordinary direct import without adding a tool to the latter" do
        updated = updater.updated_dependency_files.to_h { |file| [file.name, file.content] }
        expect(updated.fetch("tools/go.mod")).to eq(go_mod_body.sub("v1.0.0", "v1.1.0"))
        expect(updated.fetch("tools/go.sum")).to include("example.com/tools v1.1.0 h1:")
        expect(updated.fetch("app/go.mod")).to include("require example.com/tools v1.1.0\n")
        expect(updated.fetch("app/go.mod")).not_to match(/^tool\b/)
      end
    end
  end

  describe "#updated_dependency_files" do
    subject(:updated_files) { updater.updated_dependency_files }

    it { expect { updated_files }.not_to output.to_stdout }

    it "includes an updated go.mod" do
      expect(updated_files.find { |f| f.name == "go.mod" }).not_to be_nil
    end

    it "includes an updated go.sum" do
      expect(updated_files.find { |f| f.name == "go.sum" }).not_to be_nil
    end

    context "when nothing has changed" do
      let(:dependency_version) { dependency_previous_version }
      let(:requirements) { previous_requirements }

      it "raises with error report context attached" do
        expect { updated_files }.to raise_error(RuntimeError, "No files changed!") do |error|
          expect(Dependabot::ErrorReportContext.build(error: error)).to eq(
            "dependency-names" => ["rsc.io/quote"],
            "dependency-files" => ["go.mod", "go.sum"]
          )
        end
      end
    end

    context "with an indirect dependency update" do
      let(:requirements) { [] }
      let(:previous_requirements) { [] }

      it "includes an updated go.mod" do
        expect(updated_files.find { |f| f.name == "go.mod" }).not_to be_nil
      end

      it "includes an updated go.sum" do
        expect(updated_files.find { |f| f.name == "go.sum" }).not_to be_nil
      end
    end

    context "with an invalid module path" do
      let(:stderr) do
        <<~STDERR
          go get: github.com/etcd-io/bbolt@none updating to
          	github.com/etcd-io/bbolt@v1.3.5: parsing go.mod:
          	module declares its path as: go.etcd.io/bbolt
          	        but was required as: github.com/etcd-io/bbolt
        STDERR
      end

      before do
        exit_status = double(success?: false)
        allow(Open3).to receive(:capture3).and_call_original
        allow(Open3).to receive(:capture3).with("go get").and_return(["", stderr, exit_status])
      end

      it "raises a helpful error" do
        expect { updated_files }.to raise_error(Dependabot::GoModulePathMismatch)
      end
    end

    context "without a go.sum" do
      let(:project_name) { "simple" }
      let(:files) { [go_mod] }

      it "doesn't include a go.sum" do
        expect(updated_files.find { |f| f.name == "go.sum" }).to be_nil
      end
    end

    context "when go.mod specifies a pre-1.21 version but uses a 1.21 dependency" do
      let(:project_name) { "toolchain" }
      let(:files) { [go_mod] }

      it "doesn't add a toolchain directive" do
        expect(updated_files.first.content).not_to include("toolchain")
      end
    end

    context "when dealing with vendoring" do
      let(:project_name) { "vendor" }
      let(:dependency_name) { "github.com/pkg/errors" }
      let(:dependency_version) { "v0.9.1" }
      let(:dependency_previous_version) { "v0.8.0" }
      let(:requirements) do
        [{
          file: "go.mod",
          requirement: dependency_version,
          groups: [],
          source: {
            type: "default",
            source: "github.com/pkg"
          }
        }]
      end
      let(:previous_requirements) do
        [{
          file: "go.mod",
          requirement: dependency_previous_version,
          groups: [],
          source: {
            type: "default",
            source: "github.com/pkg"
          }
        }]
      end

      it "updates the go.mod" do
        expect(go_mod_body).to include("github.com/pkg/errors v0.8.0")

        updater.updated_dependency_files

        go_mod_file = updater.updated_dependency_files.find do |file|
          file.name == "go.mod"
        end

        expect(go_mod_file.content).to include "github.com/pkg/errors v0.9.1"
      end

      it "includes the vendored files" do
        expect(updater.updated_dependency_files.map(&:name)).to match_array(
          %w(
            go.mod
            go.sum
            vendor/github.com/pkg/errors/.travis.yml
            vendor/github.com/pkg/errors/Makefile
            vendor/github.com/pkg/errors/README.md
            vendor/github.com/pkg/errors/errors.go
            vendor/github.com/pkg/errors/go113.go
            vendor/github.com/pkg/errors/stack.go
            vendor/modules.txt
          )
        )
      end

      it "updates the vendor/modules.txt file to the right version" do
        modules_file = updater.updated_dependency_files.find do |file|
          file.name == "vendor/modules.txt"
        end

        expect(modules_file.content)
          .not_to include "github.com/pkg/errors v0.8.0"
        expect(modules_file.content).to include "github.com/pkg/errors v0.9.1"
      end

      it "includes the new source code" do
        # Sample to verify the source code matches:
        # https://github.com/pkg/errors/compare/v0.8.0...v0.9.1
        stack_file = updater.updated_dependency_files.find do |file|
          file.name == "vendor/github.com/pkg/errors/stack.go"
        end

        expect(stack_file.content).to include(
          <<~LINE
            Format formats the stack of Frames according to the fmt.Formatter interface.
          LINE
        )
        expect(stack_file.content).not_to include(
          <<~LINE
            segments from the beginning of the file path until the number of path
          LINE
        )
      end

      context "when a vendor directory is not checked in" do
        let(:project_name) { "go_sum" }

        it "excludes the vendored files" do
          paths = updater.updated_dependency_files.map(&:name)
          vendor_paths = paths.select { |path| path.start_with?("vendor") }
          expect(vendor_paths).to be_empty
        end
      end

      context "when there is a nested folder" do
        let(:project_name) { "nested_vendor" }
        let(:directory) { "nested" }

        let(:go_mod) do
          Dependabot::DependencyFile.new(
            name: "go.mod", content: go_mod_body, directory: directory
          )
        end
        let(:go_mod_body) do
          fixture("projects", project_name, directory, "go.mod")
        end

        let(:go_sum) do
          Dependabot::DependencyFile.new(
            name: "go.sum", content: go_sum_body, directory: directory
          )
        end
        let(:go_sum_body) do
          fixture("projects", project_name, directory, "go.sum")
        end

        it "vendors in the right directory" do
          expect(updater.updated_dependency_files.map(&:name)).to match_array(
            %w(
              go.mod
              go.sum
              vendor/github.com/pkg/errors/.travis.yml
              vendor/github.com/pkg/errors/Makefile
              vendor/github.com/pkg/errors/README.md
              vendor/github.com/pkg/errors/errors.go
              vendor/github.com/pkg/errors/go113.go
              vendor/github.com/pkg/errors/stack.go
              vendor/modules.txt
            )
          )

          updater.updated_dependency_files.map(&:directory).each do |dir|
            expect(dir).to eq("/nested")
          end
        end
      end
    end
  end

  context "with a go.work workspace" do
    let(:project_name) { "workspace" }
    let(:go_work_body) { fixture("projects", project_name, "go.work") }
    let(:go_work) do
      Dependabot::DependencyFile.new(name: "go.work", content: go_work_body, directory: "/")
    end
    let(:go_mod_body) { fixture("projects", project_name, "go.mod") }
    let(:go_mod) do
      Dependabot::DependencyFile.new(name: "go.mod", content: go_mod_body, directory: "/")
    end
    let(:libs_go_mod_body) { fixture("projects", project_name, "libs", "go.mod") }
    let(:libs_go_mod) do
      Dependabot::DependencyFile.new(name: "libs/go.mod", content: libs_go_mod_body, directory: "/")
    end
    let(:services_go_mod_body) { fixture("projects", project_name, "services", "go.mod") }
    let(:services_go_mod) do
      Dependabot::DependencyFile.new(name: "services/go.mod", content: services_go_mod_body, directory: "/")
    end
    let(:files) { [go_work, go_mod, libs_go_mod, services_go_mod] }
    let(:dependency_name) { "github.com/fatih/color" }
    let(:dependency_previous_version) { "v1.7.0" }
    let(:dependency_version) { "v1.16.0" }
    let(:previous_requirements) do
      [{
        file: "go.mod",
        requirement: dependency_previous_version,
        groups: [],
        source: { type: "default", source: dependency_name }
      }]
    end
    let(:requirements) do
      [{
        file: "go.mod",
        requirement: dependency_version,
        groups: [],
        source: { type: "default", source: dependency_name }
      }]
    end
    let(:updater) do
      described_class.new(
        dependency_files: files,
        dependencies: [dependency],
        credentials: credentials,
        repo_contents_path: repo_contents_path
      )
    end

    describe "#updated_dependency_files" do
      subject(:updated_files) { updater.updated_dependency_files }

      it "returns updated files from workspace modules" do
        expect(updated_files).not_to be_empty
      end

      it "updates go.mod files in all workspace modules that require the dependency" do
        # github.com/fatih/color appears in go.mod, libs/go.mod, and services/go.mod
        mod_files = updated_files.select { |f| f.name.end_with?("go.mod") }
        mod_file_names = mod_files.map(&:name)
        expect(mod_file_names).to include("go.mod")
        expect(mod_file_names).to include("libs/go.mod")
        expect(mod_file_names).to include("services/go.mod")
        mod_files.each do |f|
          expect(f.content).to match(%r{github\.com/fatih/color\s+#{Regexp.escape(dependency_version)}})
        end
      end

      context "when the dependency raises the workspace's Go version" do
        let(:dependency_name) { "golang.org/x/text" }
        let(:dependency_previous_version) { "v0.0.0-20170915032832-14c0d48ead0c" }
        let(:dependency_version) { "v0.24.0" }

        it "returns the workspace version bump alongside the updated modules" do
          work_file = updated_files.find { |file| file.name == "go.work" }

          expect(work_file).not_to be_nil
          expect(work_file.content).to include("go 1.23.0")
          expect(work_file.content).to include("./libs", "./services")
        end

        it "preserves the workspace version for the next grouped dependency update" do
          updated_by_name = updated_files.to_h { |file| [file.name, file] }
          next_files = files.map { |file| updated_by_name.fetch(file.name, file) }
          next_dependency = Dependabot::Dependency.new(
            name: "github.com/fatih/color",
            version: "v1.16.0",
            previous_version: "v1.7.0",
            requirements: [],
            previous_requirements: [],
            package_manager: "go_modules"
          )
          next_updater = described_class.new(
            dependency_files: next_files,
            dependencies: [next_dependency],
            credentials: credentials,
            repo_contents_path: repo_contents_path
          )

          expect { next_updater.updated_dependency_files }
            .not_to raise_error
        end
      end
    end

    describe "#updated_dependency_files when workspace has a vendor directory" do
      before do
        allow(File).to receive(:exist?).and_call_original
        allow(File).to receive(:exist?)
          .with(a_string_ending_with("vendor/modules.txt"))
          .and_return(true)
      end

      it "raises DependencyFileNotResolvable" do
        expect { updater.updated_dependency_files }
          .to raise_error(Dependabot::DependencyFileNotResolvable, /vendored workspaces are not yet supported/i)
      end
    end

    describe "#updated_dependency_files regarding `go list -m all`" do
      subject(:updated_files) { updater.updated_dependency_files }

      let(:go_work_sum_body) { fixture("projects", project_name, "go.work.sum") }
      let(:go_work_sum) do
        Dependabot::DependencyFile.new(name: "go.work.sum", content: go_work_sum_body, directory: "/")
      end
      let(:go_list_status) { instance_double(Process::Status, success?: true) }
      let(:go_list_stderr) { "" }
      let(:commands) { [] }
      let(:extra_checksum) { "example.com/missing v1.0.0/go.mod h1:AAAA=\n" }

      before do
        recorded = commands
        allow(Open3).to receive(:capture3).and_wrap_original do |original, *args|
          recorded << args.first
          next original.call(*args) unless args.first == "go list -m all"

          File.open("go.work.sum", "a") { |f| f.write(extra_checksum) }
          ["", go_list_stderr, go_list_status]
        end
      end

      context "when go.work.sum is among the dependency files" do
        let(:files) { [go_work, go_mod, libs_go_mod, services_go_mod, go_work_sum] }

        it "runs `go list -m all` once, after `go work sync` and the workspace tidy" do
          updated_files

          expect(commands.count("go list -m all")).to eq(1)
          expect(commands.index("go list -m all")).to be > commands.index("go work sync")
          expect(commands.index("go list -m all")).to be > commands.rindex("go mod tidy")
        end

        it "includes the checksums it adds to go.work.sum" do
          work_sum = updated_files.find { |f| f.name == "go.work.sum" }

          expect(work_sum).not_to be_nil
          expect(work_sum.content).to end_with(extra_checksum)
        end

        context "when `go list -m all` fails" do
          let(:go_list_status) { instance_double(Process::Status, success?: false) }
          let(:go_list_stderr) { "go: example.com/private: reading go.mod: 404 Not Found" }

          it "still returns the updated workspace files" do
            expect(updated_files.map(&:name)).to include("go.mod", "libs/go.mod", "services/go.mod")
          end
        end
      end

      context "when go.work.sum is not among the dependency files" do
        it "does not run `go list -m all`" do
          updated_files

          expect(commands).not_to include("go list -m all")
        end
      end
    end

    describe "#updated_dependency_files when go work sync fails" do
      before do
        allow_any_instance_of(Dependabot::GoModules::FileUpdater::GoModUpdater)
          .to receive(:run_go_work_sync)
          .and_raise(Dependabot::DependencyFileNotResolvable, "go work sync failed")
      end

      it "raises DependencyFileNotResolvable" do
        expect { updater.updated_dependency_files }
          .to raise_error(Dependabot::DependencyFileNotResolvable)
      end
    end
  end

  context "with a go.work workspace (no root module)" do
    let(:project_name) { "workspace_no_root_mod" }
    let(:go_work_body) { fixture("projects", project_name, "go.work") }
    let(:go_work) do
      Dependabot::DependencyFile.new(name: "go.work", content: go_work_body, directory: "/")
    end
    let(:api_go_mod_body) { fixture("projects", project_name, "api", "go.mod") }
    let(:api_go_mod) do
      Dependabot::DependencyFile.new(name: "api/go.mod", content: api_go_mod_body, directory: "/")
    end
    let(:worker_go_mod_body) { fixture("projects", project_name, "worker", "go.mod") }
    let(:worker_go_mod) do
      Dependabot::DependencyFile.new(name: "worker/go.mod", content: worker_go_mod_body, directory: "/")
    end
    let(:files) { [go_work, api_go_mod, worker_go_mod] }
    let(:dependency_name) { "rsc.io/quote" }
    let(:dependency_previous_version) { "v1.5.2" }
    let(:dependency_version) { "v1.5.3" }
    let(:previous_requirements) do
      [{
        file: "api/go.mod",
        requirement: dependency_previous_version,
        groups: [],
        source: { type: "default", source: dependency_name }
      }]
    end
    let(:requirements) do
      [{
        file: "api/go.mod",
        requirement: dependency_version,
        groups: [],
        source: { type: "default", source: dependency_name }
      }]
    end
    let(:updater) do
      described_class.new(
        dependency_files: files,
        dependencies: [dependency],
        credentials: credentials,
        repo_contents_path: repo_contents_path
      )
    end

    describe "#updated_dependency_files" do
      subject(:updated_files) { updater.updated_dependency_files }

      before do
        # Stub the low-level go subprocess calls so the test focuses on the
        # no-root-go.mod plumbing rather than real network/go-proxy access.
        allow_any_instance_of(Dependabot::GoModules::FileUpdater::GoModUpdater)
          .to receive(:run_go_get)
        allow_any_instance_of(Dependabot::GoModules::FileUpdater::GoModUpdater)
          .to receive(:run_go_work_sync)
        allow_any_instance_of(Dependabot::GoModules::FileUpdater::GoModUpdater)
          .to receive(:run_workspace_tidy)
        # Return a fake updated api/go.mod so updated_dependency_files has something to diff
        fake_mod_content = api_go_mod_body.sub("v1.5.2", "v1.5.3")
        allow_any_instance_of(Dependabot::GoModules::FileUpdater::GoModUpdater)
          .to receive(:updated_workspace_module_files)
          .and_return({ "api/go.mod" => fake_mod_content })
      end

      it "does not raise when there is no root go.mod" do
        expect { updated_files }.not_to raise_error
      end

      it "returns at least one updated file" do
        expect(updated_files).not_to be_empty
      end
    end
  end
end
