# typed: false
# frozen_string_literal: true

require "fileutils"
require "tmpdir"

require "spec_helper"
require "dependabot/shared_helpers"
require "dependabot/simple_instrumentor"
require "dependabot/workspace"

# Custom error class for testing
class EcoSystemHelperSubprocessFailed < Dependabot::SharedHelpers::HelperSubprocessFailed; end

RSpec.describe Dependabot::SharedHelpers do
  let(:spec_root) { File.join(File.dirname(__FILE__), "..") }
  let(:tmp) { Dependabot::Utils::BUMP_TMP_DIR_PATH }

  describe ".in_a_temporary_directory" do
    def existing_tmp_folders
      Dir.glob(File.join(tmp, "*"))
    end

    subject(:in_a_temporary_directory) do
      described_class.in_a_temporary_directory { output_dir.call }
    end

    let(:output_dir) { -> { Dir.pwd } }

    it "runs inside the temporary directory created" do
      expect(in_a_temporary_directory).to match(%r{#{tmp}\/dependabot_+.})
    end

    it "yields the path to the temporary directory created" do
      expect { |b| described_class.in_a_temporary_directory(&b) }
        .to yield_with_args(Pathname)
    end

    it "removes the temporary directory after use" do
      expect { in_a_temporary_directory }.not_to(change { existing_tmp_folders })
    end
  end

  describe ".in_a_temporary_repo_directory" do
    subject(:in_a_temporary_repo_directory) do
      described_class
        .in_a_temporary_repo_directory(directory, repo_contents_path) do
          on_create.call
        end
    end

    let(:directory) { "/" }
    let(:on_create) { -> { Dir.pwd } }
    let(:project_name) { "vendor_gems" }
    let(:repo_contents_path) { build_tmp_repo(project_name) }

    after do
      FileUtils.rm_rf(repo_contents_path)
    end

    it "runs inside the temporary repo directory" do
      expect(in_a_temporary_repo_directory).to eq(repo_contents_path)
    end

    context "with a valid directory" do
      let(:directory) { "vendor/cache" }
      let(:on_create) { -> { `ls .` } }

      it "yields the directory contents" do
        expect(in_a_temporary_repo_directory)
          .to include("business-1.4.0.gem")
      end
    end

    context "with a missing directory" do
      let(:directory) { "missing/directory" }

      it "creates the missing directory" do
        expect(in_a_temporary_repo_directory)
          .to eq(Pathname.new(repo_contents_path).join(directory).to_s)
      end
    end

    context "with modifications to the repo contents" do
      before do
        Dir.chdir(repo_contents_path) do
          `touch some-file.txt`
        end
      end

      let(:on_create) { -> { `stat some-file.txt 2>&1` } }

      it "resets the changes" do
        expect(in_a_temporary_repo_directory)
          .to include("No such file or directory")
      end
    end

    context "without repo_contents_path" do
      before do
        allow(described_class).to receive(:in_a_temporary_directory)
          .and_call_original
      end

      it "falls back to creating a temporary directory" do
        expect { |b| described_class.in_a_temporary_repo_directory(&b) }
          .to yield_with_args(Pathname)
        expect(described_class).to have_received(:in_a_temporary_directory)
      end
    end

    context "when there is an active workspace" do
      let(:project_name) { "simple" }
      let(:repo_contents_path) { build_tmp_repo(project_name, tmp_dir_path: Dir.tmpdir) }
      let(:workspace_path) { Pathname.new(File.join(repo_contents_path, directory)).expand_path }
      let(:workspace) { Dependabot::Workspace::Git.new(workspace_path) }

      before do
        allow(Dependabot::Workspace).to receive(:active_workspace).and_return(workspace)
      end

      it "delegates to the workspace" do
        expect(workspace).to receive(:change).and_call_original

        expect do |b|
          described_class.in_a_temporary_repo_directory(directory, repo_contents_path, &b)
        end.to yield_with_args(Pathname)
      end
    end
  end

  describe ".run_helper_subprocess" do
    subject(:run_subprocess) do
      bin_path = File.join(spec_root, "helpers/test/run.rb")
      command = "ruby #{bin_path}"
      described_class.run_helper_subprocess(
        command: command,
        function: function,
        args: args,
        env: env,
        stderr_to_stdout: stderr_to_stdout,
        error_class: error_class
      )
    end

    let(:function) { "example" }
    let(:args) { ["foo"] }
    let(:env) { nil }
    let(:stderr_to_stdout) { false }
    let(:error_class) { Dependabot::SharedHelpers::HelperSubprocessFailed }

    context "when the subprocess is successful" do
      it "returns the result" do
        expect(run_subprocess).to eq("function" => function, "args" => args)
      end

      context "with an env" do
        let(:env) { { "MIX_EXS" => "something" } }

        it "runs the function passed, as expected" do
          expect(run_subprocess).to eq("function" => function, "args" => args)
        end
      end

      context "when sending stderr to stdout" do
        let(:stderr_to_stdout) { true }
        let(:function) { "useful_error" }

        it "raises a HelperSubprocessFailed error with stderr output" do
          expect { run_subprocess }
            .to raise_error(
              Dependabot::SharedHelpers::HelperSubprocessFailed
            ) do |error|
              expect(error.message)
                .to include("Some useful error")
            end
        end
      end
    end

    context "when the subprocess fails gracefully" do
      let(:function) { "error" }

      it "raises a HelperSubprocessFailed error" do
        expect { run_subprocess }
          .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed)
      end
    end

    context "when the subprocess fails gracefully with sensitive data" do
      let(:function) { "sensitive_error" }

      it "raises a HelperSubprocessFailed error" do
        expect { run_subprocess }
          .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed) do |error|
            expect(error.message).to include("Something went wrong: https://www.example.com")
          end
      end
    end

    context "when the subprocess fails ungracefully" do
      let(:function) { "hard_error" }

      it "raises a HelperSubprocessFailed error" do
        expect { run_subprocess }
          .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed)
      end
    end

    context "when the subprocess returns a malformed error" do
      let(:function) { "malformed_error" }

      it "raises a HelperSubprocessFailed error" do
        expect { run_subprocess }
          .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed) do |error|
            expect(error.error_class).to eq("TypeError")
            expect(error.message).to eq("helper error must be a string")
          end
      end
    end

    context "when the subprocess is killed" do
      let(:function) { "killed" }

      it "raises a HelperSubprocessFailed error" do
        expect { run_subprocess }
          .to(raise_error do |error|
            expect(error)
              .to be_a(Dependabot::SharedHelpers::HelperSubprocessFailed)
            expect(error.error_context[:process_termsig]).to eq(9)
          end)
      end
    end

    context "when a custom error class is passed" do
      let(:error_class) { EcoSystemHelperSubprocessFailed }
      let(:function) { "hard_error" }

      it "raises the custom error class" do
        expect { run_subprocess }
          .to raise_error(EcoSystemHelperSubprocessFailed)
      end
    end
  end

  describe ".run_shell_command" do
    subject(:run_shell_command) do
      described_class.run_shell_command(command, env: env)
    end

    let(:command) { File.join(spec_root, "helpers/test/run_bash") + " output" }
    let(:env) { nil }

    context "when the subprocess is successful" do
      it "returns the result" do
        expect(run_shell_command).to eq("output\n")
      end
    end

    context "with bash command as argument" do
      let(:command) do
        File.join(spec_root, "helpers/test/run_bash") + " $(ps)"
      end

      it "returns the argument" do
        expect(run_shell_command).to eq("$(ps)\n")
      end

      context "when allowing unsafe shell command" do
        subject(:run_shell_command) do
          described_class
            .run_shell_command(command, allow_unsafe_shell_command: true)
        end

        it "returns the command output" do
          output = run_shell_command
          expect(output).not_to eq("$(ps)\n")
          expect(output).to include("PID")
        end
      end
    end

    context "with an argument vector" do
      let(:command) do
        [
          Gem.ruby,
          "-e",
          'require "json"; puts JSON.generate(ARGV)',
          "argument with spaces",
          '$(printf "injected")',
          "`printf injected`"
        ]
      end

      it "preserves argument boundaries without evaluating shell syntax" do
        expect(JSON.parse(run_shell_command)).to eq(
          ["argument with spaces", '$(printf "injected")', "`printf injected`"]
        )
      end

      context "with only an executable" do
        let(:command) { [File.join(spec_root, "helpers/test/run_bash")] }

        it "executes it directly" do
          expect(run_shell_command).to eq("\n")
        end
      end

      context "when the executable contains shell syntax" do
        let(:injected_path) { File.join(Dir.tmpdir, "dependabot-argv-injected-#{Process.pid}") }
        let(:command) { ["missing-command; touch #{injected_path}"] }

        before { FileUtils.rm_f(injected_path) }
        after { FileUtils.rm_f(injected_path) }

        it "does not evaluate the executable as a shell command" do
          expect { run_shell_command }
            .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, /No such file or directory/)
          expect(File).not_to exist(injected_path)
        end
      end

      context "with an environment variable" do
        let(:command) { [File.join(spec_root, "helpers/test/run_bash"), "output"] }
        let(:env) { { "TEST_ENV" => "prefix:" } }

        it "is available to the command" do
          expect(run_shell_command).to eq("prefix:output\n")
        end
      end

      context "without redirecting stderr" do
        subject(:run_shell_command) do
          described_class.run_shell_command(command, stderr_to_stdout: false)
        end

        let(:command) { [File.join(spec_root, "helpers/test/run_bash"), "output"] }

        it "returns stdout" do
          expect(run_shell_command).to eq("output\n")
        end
      end

      context "when the subprocess exits" do
        let(:command) { [File.join(spec_root, "helpers/test/error_bash"), "disk"] }

        it "raises a HelperSubprocessFailed error with a readable command" do
          expect { run_shell_command }
            .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed) do |error|
              expect(error.message).to include("No space left on device")
              expect(error.error_context[:command]).to eq(Shellwords.join(command))
            end
        end
      end

      context "when the argument vector is empty" do
        let(:command) { [] }

        it "raises an argument error" do
          expect { run_shell_command }.to raise_error(ArgumentError, "command must not be empty")
        end
      end

      context "when allowing an unsafe shell command" do
        subject(:run_shell_command) do
          described_class.run_shell_command(command, allow_unsafe_shell_command: true)
        end

        it "raises an argument error" do
          expect { run_shell_command }
            .to raise_error(
              ArgumentError,
              "allow_unsafe_shell_command cannot be used with an argument vector"
            )
        end
      end
    end

    context "with an environment variable" do
      let(:env) { { "TEST_ENV" => "prefix:" } }

      it "is available to the command" do
        expect(run_shell_command).to eq("prefix:output\n")
      end
    end

    context "with a fingerprint" do
      let(:arguments) { [RbConfig.ruby, "-e", "exit 1", "secret-argument"] }
      let(:environment) { { "HEX_API_KEY" => "secret-key" } }
      let(:fingerprint) { "mix hex.repo add <credentials>" }

      it "uses the fingerprint for debug output" do
        debug_command = lambda do
          described_class.run_shell_command(
            [RbConfig.ruby, "-e", "exit", "secret-argument"],
            env: environment,
            fingerprint: fingerprint
          )
        end

        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with("DEBUG_HELPERS").and_return("true")

        expect(&debug_command).to output("#{fingerprint}\n").to_stdout
      end

      it "uses the fingerprint instead of command arguments or environment in error context" do
        run_command = lambda do
          described_class.run_shell_command(arguments, env: environment, fingerprint: fingerprint)
        end

        expect(&run_command).to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed) do |error|
          expect(error.error_context[:command]).to eq(fingerprint)
          expect(error.error_context.to_s).not_to include("secret-argument")
          expect(error.error_context.to_s).not_to include("secret-key")
        end
      end
    end

    context "when the subprocess exits" do
      let(:command) { File.join(spec_root, "helpers/test/error_bash") }

      it "raises a HelperSubprocessFailed error" do
        expect { run_shell_command }
          .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed)
      end
    end

    context "when the subprocess exits with out of disk error" do
      let(:command) { File.join(spec_root, "helpers/test/error_bash disk") }

      it "raises a HelperSubprocessFailed out of disk error" do
        expect { run_shell_command }
          .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed) do |error|
            expect(error.message).to include("No space left on device")
          end
      end

      context "when the subprocess exits with out of memory error" do
        let(:command) { File.join(spec_root, "helpers/test/error_bash memory") }

        it "raises a HelperSubprocessFailed out of memory error" do
          expect { run_shell_command }
            .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed) do |error|
              expect(error.message).to include("MemoryError")
            end
        end
      end
    end
  end

  describe Dependabot::SharedHelpers::HelperSubprocessFailed do
    subject(:fingerprint) do
      described_class.new(message: "failed", error_context: error_context).sentry_context[:fingerprint]
    end

    context "with an explicit fingerprint" do
      let(:error_context) { { command: "git clone https://example.com/a.git /tmp/x", fingerprint: "git clone <url>" } }

      it "uses it unchanged" do
        expect(fingerprint).to eq(["git clone <url>"])
      end
    end

    context "with a command containing run-specific values" do
      let(:error_context) do
        {
          command: "git clone --no-recurse-submodules https://github.com/org/repo.git " \
                   "/home/dependabot/dependabot-updater/tmp/d20250101-1-abc123/repo"
        }
      end

      it "replaces URLs and paths with placeholders" do
        expect(fingerprint).to eq(["git clone --no-recurse-submodules <url> <path>"])
      end
    end

    context "with commands that differ only by package version" do
      it "groups them together" do
        fingerprints = ["corepack npm@12.2.3 install", "corepack npm@12 install"].map do |command|
          described_class.new(message: "failed", error_context: { command: command }).sentry_context[:fingerprint]
        end

        expect(fingerprints.uniq).to eq([["corepack npm@<version> install"]])
      end
    end

    context "with values that only look like run-specific ones" do
      let(:error_context) { { command: "git ls-remote git@github.com:org/repo.git /tmpfile" } }

      it "leaves them unchanged" do
        expect(fingerprint).to eq(["git ls-remote git@github.com:org/repo.git /tmpfile"])
      end
    end

    context "without a command or fingerprint" do
      let(:error_context) { { function: "update" } }

      it "has no fingerprint" do
        expect(fingerprint).to eq([nil])
      end
    end
  end

  describe ".escape_command" do
    subject(:escape_command) do
      described_class.escape_command(command)
    end

    let(:command) { "yes | foo=1 &  'na=1'  name  > file" }

    it do
      expect(escape_command).to eq("yes \\| foo\\=1 \\& \\'na\\=1\\' name \\> file")
    end

    context "when empty" do
      let(:command) { "" }

      it { is_expected.to eq("") }
    end
  end

  describe ".excon_headers" do
    it "includes dependabot user-agent header" do
      expect(described_class.excon_headers).to include(
        "User-Agent" => %r{
          dependabot-core/#{Dependabot::VERSION}\s|
          excon/[\.0-9]+\s|
          ruby/[\.0-9]+\s\(.+\)\s|
          (|
          \+https://github.com/dependabot/|dependabot-core|
          )|
        }xo
      )
    end

    it "allows extra headers" do
      expect(
        described_class.excon_headers(
          "Accept" => "text/html"
        )
      ).to include(
        "User-Agent" => /dependabot/,
        "Accept" => "text/html"
      )
    end

    it "allows overriding user-agent headers" do
      expect(
        described_class.excon_headers(
          "User-Agent" => "custom"
        )
      ).to include(
        "User-Agent" => "custom"
      )
    end
  end

  describe ".excon_defaults" do
    subject(:excon_defaults) do
      described_class.excon_defaults
    end

    it "includes the defaults" do
      expect(excon_defaults).to eq(
        instrumentor: Dependabot::SimpleInstrumentor,
        connect_timeout: 5,
        write_timeout: 5,
        read_timeout: 20,
        retry_limit: 4,
        omit_default_port: true,
        middlewares: described_class.excon_middleware,
        headers: described_class.excon_headers
      )
    end

    it "allows overriding options and merges headers" do
      expect(
        described_class.excon_defaults(
          read_timeout: 30,
          headers: {
            "Accept" => "text/html"
          }
        )
      ).to include(
        connect_timeout: 5,
        write_timeout: 5,
        read_timeout: 30,
        omit_default_port: true,
        middlewares: described_class.excon_middleware,
        headers: {
          "User-Agent" => /dependabot/,
          "Accept" => "text/html"
        }
      )
    end
  end

  describe ".with_git_configured" do
    let(:config_header) { "Generated by dependabot/dependabot-core" }
    let(:credentials) { [] }
    let(:git_config_path) { File.expand_path("XXXXXXXXXXXXXXXX.gitconfig", tmp) }
    let(:git_store_path) { File.join(Dir.pwd, "XXXXXXXXXXXXXXXX.git.store") }
    let(:configured_git_config) { with_git_configured { `cat #{git_config_path}` } }
    let(:configured_git_credentials) { with_git_configured { `cat #{git_store_path}` } }

    let(:credentials_helper) do
      <<~CONFIG.chomp
        [credential]
        	helper = !#{described_class.credential_helper_path} --file #{Dir.pwd}/XXXXXXXXXXXXXXXX.git.store
      CONFIG
    end

    def alternatives(host)
      <<~CONFIG.chomp
        [url "https://#{host}/"]
        	insteadOf = ssh://git@#{host}/
        	insteadOf = ssh://git@#{host}:
        	insteadOf = git@#{host}:
        	insteadOf = git@#{host}/
        	insteadOf = git://#{host}/
      CONFIG
    end

    def with_git_configured(&block)
      Dependabot::SharedHelpers.with_git_configured(credentials: credentials, &block)
    end

    before do
      allow(SecureRandom).to receive(:hex).and_return("XXXXXXXXXXXXXXXX")
    end

    context "when the global .gitconfig has a safe directory" do
      before do
        Open3.capture2("git config --global --add safe.directory /home/dependabot/dependabot-core/repo")
      end

      after do
        Open3.capture2("git config --global --unset safe.directory /home/dependabot/dependabot-core/repo")
      end

      it "is preserved in the temporary .gitconfig" do
        RSpec::Mocks.with_temporary_scope do
          allow(FileUtils).to receive(:rm_f).with(git_config_path)
          allow(FileUtils).to receive(:rm_f).with(git_store_path)
          expect(configured_git_config).to include("directory = /home/dependabot/dependabot-core/repo")
        end
      ensure
        FileUtils.rm_f git_config_path
        FileUtils.rm_f git_store_path
      end

      context "when the global .gitconfig has two safe directories" do
        before do
          Open3.capture2("git config --global --add safe.directory /home/dependabot/dependabot-core/repo2")
        end

        after do
          Open3.capture2("git config --global --unset safe.directory /home/dependabot/dependabot-core/repo2")
        end

        it "is preserved in the temporary .gitconfig" do
          expect(configured_git_config).to include("directory = /home/dependabot/dependabot-core/repo")
          expect(configured_git_config).to include("directory = /home/dependabot/dependabot-core/repo2")
        end
      end
    end

    context "when providing no extra credentials" do
      let(:credentials) { [] }

      it "creates a .gitconfig that contains the Dependabot header" do
        expect(configured_git_config).to include(config_header)
      end

      it "creates a .gitconfig that contains the credentials helper" do
        expect(configured_git_config).to include(credentials_helper)
      end

      it "creates a .gitconfig that contains the github.com alternatives" do
        expect(configured_git_config).to include(alternatives("github.com"))
      end

      it "creates a git credentials store that is empty" do
        expect(configured_git_credentials).to eq("")
      end
    end

    context "when providing github.com credentials" do
      let(:credentials) do
        [
          {
            "type" => "git_source",
            "host" => "github.com",
            "username" => "x-access-token",
            "password" => "fake-token"
          }
        ]
      end

      it "creates a .gitconfig that contains the Dependabot header" do
        expect(configured_git_config).to include(config_header)
      end

      it "creates a .gitconfig that contains the credentials helper" do
        expect(configured_git_config).to include(credentials_helper)
      end

      it "creates a .gitconfig that contains the github.com alternatives" do
        expect(configured_git_config).to include(alternatives("github.com"))
      end

      it "creates a git credentials store that contains github.com credentials" do
        expect(configured_git_credentials).to eq("https://x-access-token:fake-token@github.com\n")
      end
    end

    context "when providing multiple github.com credentials" do
      let(:credentials) do
        [
          {
            "type" => "git_source",
            "host" => "github.com",
            "username" => "x-access-token",
            "password" => "v1.fake-token"
          },
          {
            "type" => "git_source",
            "host" => "github.com",
            "username" => "x-access-token",
            "password" => "fake-token"
          }
        ]
      end

      it "creates a git credentials store that contains non-app-token github.com credentials" do
        expect(configured_git_credentials).to eq("https://x-access-token:fake-token@github.com\n")
      end
    end

    context "when providing private git_source credentials" do
      let(:credentials) do
        [
          {
            "type" => "git_source",
            "host" => "private.com",
            "username" => "x-access-token",
            "password" => "fake-token"
          }
        ]
      end

      it "creates a .gitconfig that contains the Dependabot header" do
        expect(configured_git_config).to include(config_header)
      end

      it "creates a .gitconfig that contains the credentials helper" do
        expect(configured_git_config).to include(credentials_helper)
      end

      it "creates a .gitconfig that contains the github.com alternatives" do
        expect(configured_git_config).to include(alternatives("github.com"))
      end

      it "creates a .gitconfig that contains the private.com alternatives" do
        expect(configured_git_config).to include(alternatives("private.com"))
      end

      it "creates a git credentials store that contains private git credentials" do
        expect(configured_git_credentials).to eq("https://x-access-token:fake-token@private.com\n")
      end
    end

    context "when providing git_source host without credentials" do
      let(:credentials) do
        [
          {
            "type" => "git_source",
            "host" => "git.testinternal.dev"
          }
        ]
      end

      it "creates a .gitconfig that contains the git.testinternal.dev alternatives" do
        expect(configured_git_config).to include(alternatives("git.testinternal.dev"))
      end

      it "creates a git credentials store with unauthenticated URL" do
        expect(configured_git_credentials).to eq("https://git.testinternal.dev\n")
      end
    end

    context "when providing git_source with partial credentials" do
      let(:credentials) do
        [
          {
            "type" => "git_source",
            "host" => "git.testinternal.dev",
            "username" => "git"
          }
        ]
      end

      it "creates a .gitconfig that contains the git.testinternal.dev alternatives" do
        expect(configured_git_config).to include(alternatives("git.testinternal.dev"))
      end

      it "creates a git credentials store with unauthenticated URL when password is missing" do
        expect(configured_git_credentials).to eq("https://git.testinternal.dev\n")
      end
    end

    context "when providing mixed credentials with git.testinternal.dev" do
      let(:credentials) do
        [
          {
            "type" => "git_source",
            "host" => "github.com",
            "username" => "x-access-token",
            "password" => "github-token"
          },
          {
            "type" => "git_source",
            "host" => "git.testinternal.dev"
          }
        ]
      end

      it "creates a git credentials store with mixed authenticated and unauthenticated URLs" do
        expect(configured_git_credentials).to eq(
          "https://git.testinternal.dev\n" \
          "https://x-access-token:github-token@github.com\n"
        )
      end

      it "creates git rewrite rules for both hosts" do
        expect(configured_git_config).to include(alternatives("github.com"))
        expect(configured_git_config).to include(alternatives("git.testinternal.dev"))
      end
    end

    context "when the host has run out of disk space" do
      before do
        allow(File).to receive(:open)
          .with(git_config_path, anything)
          .and_raise(Errno::ENOSPC)
        allow(FileUtils).to receive(:rm_f)
          .with(git_config_path)
        allow(FileUtils).to receive(:rm_f)
          .with(git_store_path)
      end

      specify { expect { configured_git_config }.to raise_error(Dependabot::OutOfDisk) }
    end
  end

  describe ".handle_json_parse_error" do
    subject(:handle_json_parse_error) do
      described_class.handle_json_parse_error(stdout, stderr, error_context, error_class)
    end

    let(:stdout) { "" }
    let(:stderr) { "" }
    let(:error_context) { { command: "test_command", function: "test_function", args: [] } }
    let(:error_class) { Dependabot::SharedHelpers::HelperSubprocessFailed }

    context "when stdout is not empty" do
      let(:stdout) { "Some stdout message" }

      it "raises HelperSubprocessFailed with stdout message" do
        expect { raise handle_json_parse_error }
          .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, "Some stdout message")
      end
    end

    context "when stdout is empty but stderr is not empty" do
      let(:stderr) { "Some stderr message" }

      it "raises HelperSubprocessFailed with stderr message" do
        expect { raise handle_json_parse_error }
          .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, "Some stderr message")
      end
    end

    context "when both stdout and stderr are empty" do
      it "raises HelperSubprocessFailed with default message" do
        expect { raise handle_json_parse_error }
          .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, "No output from command")
      end
    end

    context "when a custom error class is passed" do
      let(:stdout) { "Some stdout message" }
      let(:error_class) { EcoSystemHelperSubprocessFailed }

      it "raises the custom error class with stdout message" do
        expect { raise handle_json_parse_error }
          .to raise_error(EcoSystemHelperSubprocessFailed, "Some stdout message")
      end
    end
  end

  describe ".sanitize_env_for_logging" do
    it "returns nil when env is nil" do
      expect(described_class.sanitize_env_for_logging(nil)).to be_nil
    end

    it "redacts keys containing TOKEN" do
      env = {
        "COREPACK_NPM_REGISTRY" => "https://registry.npmjs.org",
        "COREPACK_NPM_TOKEN" => "npm_1234567890abcdefghijklmnopqrstuvwxyz",
        "registry" => "https://custom-registry.com"
      }

      sanitized = described_class.sanitize_env_for_logging(env)

      expect(sanitized["COREPACK_NPM_REGISTRY"]).to eq("https://registry.npmjs.org")
      expect(sanitized["COREPACK_NPM_TOKEN"]).to eq("<redacted>")
      expect(sanitized["registry"]).to eq("https://custom-registry.com")
    end

    it "redacts base64-encoded tokens" do
      env = {
        "COREPACK_NPM_REGISTRY" => "https://jfrogghdemo.jfrog.io/artifactory/api/npm/db-dependabot-local/",
        "COREPACK_NPM_TOKEN" => "dGVzdFRva2VuOjAxOjEyMzQ1Njc4OTA6YUJjRGVGZ0hpSmtMbU5vUHFSc1R1VndYeVo=",
        "registry" => "https://jfrogghdemo.jfrog.io/artifactory/api/npm/db-dependabot-local/"
      }

      sanitized = described_class.sanitize_env_for_logging(env)

      expect(sanitized["COREPACK_NPM_REGISTRY"]).to eq("https://jfrogghdemo.jfrog.io/artifactory/api/npm/db-dependabot-local/")
      expect(sanitized["COREPACK_NPM_TOKEN"]).to eq("<redacted>")
      expect(sanitized["registry"]).to eq("https://jfrogghdemo.jfrog.io/artifactory/api/npm/db-dependabot-local/")
    end

    it "redacts keys ending in a KEY segment" do
      env = {
        "SHORT_KEY" => "short",
        "hex_api_key" => "api-key",
        "COREPACK_INTEGRITY_KEYS" => "integrity-config",
        "KEY_PATH" => "/path/to/key",
        "LONG_VALUE" => "a" * 50,
        "SOME_TOKEN" => "should-be-redacted"
      }

      sanitized = described_class.sanitize_env_for_logging(env)

      expect(sanitized["SHORT_KEY"]).to eq("<redacted>")
      expect(sanitized["hex_api_key"]).to eq("<redacted>")
      expect(sanitized["COREPACK_INTEGRITY_KEYS"]).to eq("integrity-config")
      expect(sanitized["KEY_PATH"]).to eq("/path/to/key")
      expect(sanitized["LONG_VALUE"]).to eq("a" * 50)
      expect(sanitized["SOME_TOKEN"]).to eq("<redacted>")
    end

    it "redacts any key containing TOKEN case-insensitively" do
      env = {
        "REGISTRY_URL" => "https://very-long-registry-url.example.com/path/to/registry",
        "TOKEN" => "short",
        "auth_token" => "another-token",
        "NPM_TOKEN" => "npm-token-value"
      }

      sanitized = described_class.sanitize_env_for_logging(env)

      expect(sanitized["REGISTRY_URL"]).to eq("https://very-long-registry-url.example.com/path/to/registry")
      expect(sanitized["TOKEN"]).to eq("<redacted>")
      expect(sanitized["auth_token"]).to eq("<redacted>")
      expect(sanitized["NPM_TOKEN"]).to eq("<redacted>")
    end

    it "handles empty hash" do
      env = {}
      sanitized = described_class.sanitize_env_for_logging(env)
      expect(sanitized).to eq({})
    end
  end
end
