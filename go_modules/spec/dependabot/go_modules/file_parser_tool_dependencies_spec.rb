# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/go_modules/file_parser"
require "dependabot/workspace"
require "support/go_module_proxy"

RSpec.describe Dependabot::GoModules::FileParser do
  extend T::Sig
  include GoModuleProxy

  sig { returns(T::Array[Dependabot::Dependency]) }
  subject(:dependencies) { described_class.new(dependency_files: files, repo_contents_path: repo_contents_path).parse }

  # rubocop:disable RSpec/ScatteredLet -- Keep each Sorbet signature attached to its declaration.
  sig { returns(T::Array[Dependabot::DependencyFile]) }
  let(:files) { [] }

  sig { returns(String) }
  let(:repo_contents_path) { write_tmp_repo(files) }

  sig { returns(String) }
  let(:tool_source) { "package main\nfunc main() {}\n" }
  # rubocop:enable RSpec/ScatteredLet

  around { |example| GoModuleProxy.with_proxy { example.run } }

  before do
    %w(v1.0.0 v1.1.0).each do |version|
      parent_files = [
        Dependabot::DependencyFile.new(name: "go.mod", content: "module example.com/tools\n\ngo 1.24\n"),
        Dependabot::DependencyFile.new(name: "main.go", content: tool_source)
      ]
      if version == "v1.0.0"
        parent_files << Dependabot::DependencyFile.new(name: "cmd/generate/main.go", content: tool_source)
      end
      publish_go_module("example.com/tools", version, parent_files)

      package = version == "v1.0.0" ? "other" : "generate"
      publish_go_module(
        "example.com/tools/cmd",
        version,
        [
          Dependabot::DependencyFile.new(name: "go.mod", content: "module example.com/tools/cmd\n\ngo 1.24\n"),
          Dependabot::DependencyFile.new(name: "#{package}/main.go", content: tool_source)
        ]
      )
    end
  end

  context "with version-specific workspace replacements" do
    # rubocop:disable RSpec/ScatteredLet -- Keep each Sorbet signature attached to its declaration.
    sig { returns(String) }
    let(:replacement_file) { "go.work" }

    sig { returns(String) }
    let(:replacement_version) { "v1.0.0" }

    sig { returns(String) }
    let(:other_requirement) { "require example.com/tools v1.1.0 // indirect\n" }

    sig { returns(String) }
    let(:tool_directives) { "tool example.com/tools\n" }

    sig { returns(T::Array[Dependabot::DependencyFile]) }
    let(:files) do
      target = replacement_file == "go.work" ? "./fork" : "../fork"
      replacement = "replace example.com/tools #{replacement_version} => #{target}\n"
      [
        Dependabot::DependencyFile.new(name: "go.work", content: "go 1.24\nuse (\n ./tools\n ./app\n)\n"),
        Dependabot::DependencyFile.new(name: "tools/go.mod", content: <<~MOD),
          module example.com/project
          go 1.24
          require example.com/tools v1.0.0 // indirect
          #{tool_directives}
        MOD
        Dependabot::DependencyFile.new(
          name: "app/go.mod",
          content: "module example.com/app\n\ngo 1.24\n#{other_requirement}"
        ),
        Dependabot::DependencyFile.new(name: "fork/go.mod", content: "module example.com/tools\n\ngo 1.24\n"),
        Dependabot::DependencyFile.new(name: "fork/main.go", content: tool_source)
      ].each do |file|
        file.content = "#{file.content}#{replacement}" if file.name == replacement_file
      end
    end

    # rubocop:enable RSpec/ScatteredLet

    it "promotes the unreplaced selected version while retaining the declaring member's pin" do
      expect_unreplaced_tool
    end

    context "when the selected version is replaced" do
      sig { returns(String) }
      let(:replacement_version) { "v1.1.0" }

      it "does not promote the tool even though its pinned version is not replaced" do
        expect(dependencies.find { |dependency| dependency.name == "example.com/tools" })
          .to have_attributes(requirements: [])
      end
    end

    context "when the replacement does not contain every declared tool" do
      # rubocop:disable RSpec/ScatteredLet -- Keep each Sorbet signature attached to its declaration.
      sig { returns(String) }
      let(:replacement_version) { "v1.1.0" }

      sig { returns(String) }
      let(:tool_directives) { "tool (\n example.com/tools\n example.com/tools/cmd/missing\n)\n" }
      # rubocop:enable RSpec/ScatteredLet

      it "does not let an unresolved package promote a confirmed replaced module" do
        allow(Dependabot.logger).to receive(:warn)

        expect(dependencies.find { |dependency| dependency.name == "example.com/tools" })
          .to have_attributes(requirements: [])
        expect(Dependabot.logger).to have_received(:warn).with(%r{example\.com/tools/cmd/missing})
      end
    end

    context "when another member declares the replacement" do
      sig { returns(String) }
      let(:replacement_file) { "app/go.mod" }

      it "promotes the unreplaced selected version" do
        expect_unreplaced_tool
      end

      context "when the selected version is replaced" do
        sig { returns(String) }
        let(:replacement_version) { "v1.1.0" }

        it "leaves the tool indirect" do
          expect(dependencies.find { |dependency| dependency.name == "example.com/tools" })
            .to have_attributes(requirements: [])
        end
      end
    end

    context "when a transitive requirement selects the higher version" do
      sig { returns(String) }
      let(:other_requirement) { "require example.com/driver v1.0.0 // indirect\n" }

      before do
        publish_go_module(
          "example.com/driver",
          "v1.0.0",
          [
            Dependabot::DependencyFile.new(name: "go.mod", content: <<~MOD)
              module example.com/driver
              go 1.24
              require example.com/tools v1.1.0
            MOD
          ]
        )
      end

      it "promotes the unreplaced selected version" do
        expect_unreplaced_tool
      end

      context "when the selected version is replaced" do
        sig { returns(String) }
        let(:replacement_version) { "v1.1.0" }

        it "leaves the tool indirect" do
          expect(dependencies.find { |dependency| dependency.name == "example.com/tools" })
            .to have_attributes(requirements: [])
        end
      end
    end

    context "when the declaring member replaces its own pinned requirement" do
      sig { returns(String) }
      let(:replacement_file) { "tools/go.mod" }

      it "keeps the declaring member's requirement excluded" do
        expect(dependencies.find { |dependency| dependency.name == "example.com/tools" })
          .to have_attributes(requirements: [])
      end
    end

    context "when the lookup fails" do
      before { stub_tool_lookup_failure }

      it "logs the failure and keeps the existing replacement exclusion" do
        expect(dependencies.find { |dependency| dependency.name == "example.com/tools" })
          .to have_attributes(requirements: [])
        expect(Dependabot.logger).to have_received(:warn).with(%r{/go\.work})
      end

      context "when the offline classification promotes the tool" do
        sig { returns(String) }
        let(:replacement_version) { "v1.1.0" }

        it "retains that classification" do
          expect(dependencies.select(&:top_level?).map(&:name)).to contain_exactly("example.com/tools")
        end
      end
    end

    context "when Go cannot resolve the package" do
      sig { returns(String) }
      let(:replacement_version) { "v1.1.0" }

      before do
        allow(Dependabot.logger).to receive(:warn)
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_call_original
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
          .with(start_with("go", "list"), any_args).and_return("")
      end

      it "does not confuse a missing result with a confirmed replacement" do
        expect(dependencies.select(&:top_level?).map(&:name)).to contain_exactly("example.com/tools")
        expect(Dependabot.logger).to have_received(:warn).with(%r{example\.com/tools})
      end
    end

    context "when preparing the checkout fails" do
      sig { returns(String) }
      let(:replacement_version) { "v1.1.0" }

      it "logs the failure and preserves the offline classification" do
        allow(Dependabot.logger).to receive(:warn)
        allow(Dependabot::SharedHelpers).to receive(:reset_git_repo)
          .and_raise(Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                       message: "checkout unavailable", error_context: {}
                     ))

        expect(dependencies.select(&:top_level?).map(&:name)).to contain_exactly("example.com/tools")
        expect(Dependabot.logger).to have_received(:warn).with(%r{/go\.work})
      end
    end

    sig { void }
    def expect_unreplaced_tool
      owner = T.must(dependencies.find { |dependency| dependency.name == "example.com/tools" })
      expect(owner).to have_attributes(version: "1.0.0")
      expect(owner.requirements).to contain_exactly(
        { file: "tools/go.mod", requirement: "v1.0.0", groups: [],
          source: { type: "default", source: "example.com/tools" } }
      )
      expect(Dir.glob("**/*.sum", base: repo_contents_path)).to be_empty
    end
  end

  context "with a version-specific standalone replacement" do
    sig { returns(T::Array[Dependabot::DependencyFile]) }
    let(:files) do
      [
        Dependabot::DependencyFile.new(name: "go.mod", content: <<~MOD)
          module example.com/project
          go 1.24
          require example.com/tools v1.0.0 // indirect
          tool example.com/tools
          replace example.com/tools v1.1.0 => ./fork
        MOD
      ]
    end

    it "keeps unambiguous standalone tools on the offline path" do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_call_original

      expect(dependencies.select(&:top_level?).map(&:name)).to contain_exactly("example.com/tools")
      expect(Dependabot::SharedHelpers).not_to have_received(:run_shell_command)
        .with(start_with("go", "list"), any_args)
    end
  end

  context "when supplied files change the tool provider" do
    # rubocop:disable RSpec/ScatteredLet -- Keep each Sorbet signature attached to its declaration.
    sig { returns(String) }
    let(:manifest) do
      <<~MOD
        module example.com/project
        go 1.24
        require (
          example.com/tools v1.0.0 // indirect
          example.com/tools/cmd v1.0.0 // indirect
        )
        tool example.com/tools/cmd/generate
      MOD
    end

    sig { returns(T::Array[Dependabot::DependencyFile]) }
    let(:initial_files) { [Dependabot::DependencyFile.new(name: "go.mod", content: manifest)] }

    sig { returns(T::Array[Dependabot::DependencyFile]) }
    let(:original_files) { files_with_checksums(initial_files) }

    sig { returns(T::Array[Dependabot::DependencyFile]) }
    let(:files) do
      files_with_checksums(
        [Dependabot::DependencyFile.new(name: "go.mod", content: manifest.gsub("v1.0.0", "v1.1.0"))]
      )
    end

    sig { returns(String) }
    let(:repo_contents_path) { write_tmp_repo(original_files) }
    # rubocop:enable RSpec/ScatteredLet

    it "finds the new provider without leaving changes in the reset checkout" do
      expect_current_tool_files
    end

    context "with a managed workspace containing uncommitted changes" do
      before { prepare_managed_workspace }
      after { Dependabot::Workspace.cleanup! }

      it "parses old and current inputs without overwriting the pending update" do
        expect_pending_files_preserved(["example.com/tools"], ["example.com/tools/cmd"])
      end

      it "preserves pending files and stashes when the lookup times out" do
        stub_tool_lookup_failure(error_class: "Timeout::Error")
        expect_pending_files_preserved([], [])
      end
    end

    context "when go.work switches members without a root go.mod" do
      # rubocop:disable RSpec/ScatteredLet -- Keep each Sorbet signature attached to its declaration.
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:initial_files) do
        [
          Dependabot::DependencyFile.new(name: "go.work", content: "go 1.24\nuse ./before\n"),
          Dependabot::DependencyFile.new(name: "before/go.mod", content: manifest)
        ]
      end

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:files) do
        files_with_checksums(
          [
            Dependabot::DependencyFile.new(name: "go.work", content: "go 1.24\nuse ./after\n"),
            Dependabot::DependencyFile.new(name: "after/go.mod", content: manifest.gsub("v1.0.0", "v1.1.0"))
          ]
        )
      end

      # rubocop:enable RSpec/ScatteredLet

      it "uses the supplied workspace and new member without changing the reset checkout" do
        expect_current_tool_files
      end

      context "with a managed workspace containing uncommitted changes" do
        before { prepare_managed_workspace }
        after { Dependabot::Workspace.cleanup! }

        it "parses both workspace snapshots without overwriting the pending update" do
          expect_pending_files_preserved(["example.com/tools"], ["example.com/tools/cmd"])
        end

        it "removes files needed only by the previous snapshot" do
          File.delete(File.join(repo_contents_path, "before/go.mod"))

          expect_pending_files_preserved(["example.com/tools"], ["example.com/tools/cmd"])
        end

        it "preserves pending files and stashes when the lookup times out" do
          stub_tool_lookup_failure(error_class: "Timeout::Error")
          expect_pending_files_preserved([], [])
        end
      end
    end

    sig { void }
    def expect_current_tool_files
      before_lookup = workspace_state(repo_contents_path)
      expect(dependencies.select(&:top_level?).map(&:name)).to contain_exactly("example.com/tools/cmd")
      expect(workspace_state(repo_contents_path)).to eq(before_lookup)
    end

    sig { void }
    def prepare_managed_workspace
      Dependabot::Workspace.setup(repo_contents_path: repo_contents_path, directory: Pathname.new("/"))
      files.each do |file|
        path = File.join(repo_contents_path, file.name)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, file.content)
      end
      File.write(File.join(repo_contents_path, "pending.txt"), "another pending update\n")
    end

    sig { params(previous_owners: T::Array[String], current_owners: T::Array[String]).void }
    def expect_pending_files_preserved(previous_owners, current_owners)
      before_lookup = workspace_state(repo_contents_path)
      previous = described_class.new(dependency_files: original_files, repo_contents_path: repo_contents_path).parse
      expect(previous.select(&:top_level?).map(&:name)).to match_array(previous_owners)
      expect(dependencies.select(&:top_level?).map(&:name)).to match_array(current_owners)
      expect(workspace_state(repo_contents_path)).to eq(before_lookup)
    end
  end

  sig { params(error_class: String).void }
  def stub_tool_lookup_failure(error_class: "HelperSubprocessFailed")
    allow(Dependabot.logger).to receive(:warn)
    allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_call_original
    allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
      .with(start_with("go", "list"), any_args)
      .and_raise(Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                   message: "lookup failed", error_context: {}, error_class: error_class
                 ))
  end

  sig { params(files: T::Array[Dependabot::DependencyFile]).returns(T::Array[Dependabot::DependencyFile]) }
  def files_with_checksums(files)
    repo = write_tmp_repo(files)
    mod = T.must(files.find { |file| file.name.end_with?("go.mod") })
    workspace = files.any? { |file| file.name == "go.work" } ? File.join(repo, "go.work") : "off"
    Dependabot::SharedHelpers.run_shell_command(
      %w(go mod download all), cwd: File.join(repo, File.dirname(mod.name)), env: { "GOWORK" => workspace }
    )
    files + Dir.glob("**/*.sum", base: repo).map do |name|
      Dependabot::DependencyFile.new(name: name, content: File.read(File.join(repo, name)))
    end
  end

  sig { params(repo: String).returns([String, String, T::Hash[String, String]]) }
  def workspace_state(repo)
    paths = Dir.glob("**/*", base: repo).select { |path| File.file?(File.join(repo, path)) }
    [
      Dependabot::SharedHelpers.run_shell_command(["git", "status", "--porcelain"], cwd: repo),
      Dependabot::SharedHelpers.run_shell_command(%w(git stash list), cwd: repo),
      paths.to_h { |path| [path, File.binread(File.join(repo, path))] }
    ]
  end
end
