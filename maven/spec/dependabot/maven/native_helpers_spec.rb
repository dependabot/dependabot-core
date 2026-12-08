# typed: false
# Sorbet cannot infer types for values assigned inside mock callbacks. https://srb.help/7001
# frozen_string_literal: true

require "shellwords"
require "sorbet-runtime"
require "spec_helper"
require "dependabot/maven/native_helpers"

RSpec.describe Dependabot::Maven::NativeHelpers do
  def wrapper_failure(output)
    Dependabot::SharedHelpers::HelperSubprocessFailed.new(
      message: output,
      error_context: { command: "mvn ..." }
    )
  end

  def capture_wrapper_error(output)
    described_class.handle_wrapper_error(wrapper_failure(output))
    nil
  rescue Dependabot::DependabotError => e
    e
  end

  describe "wrapper_mirror" do
    it "mirrors Central without replacing project repositories" do
      mirror = described_class.wrapper_mirror("https://repo.example.test/maven&releases")

      expect(Dependabot::Maven::Shared::MavenSettings.xml(mirror: mirror)).to eq(<<~XML)
        <settings>
          <proxies>
            <proxy>
              <id>dependabot-proxy</id>
              <active>true</active>
              <protocol>http</protocol>
              <host>${env.PROXY_HOST}</host>
              <port>1080</port>
            </proxy>
          </proxies>
          <mirrors>
            <mirror>
              <id>dependabot-wrapper-mirror</id>
              <mirrorOf>central</mirrorOf>
              <url>https://repo.example.test/maven&amp;releases</url>
            </mirror>
          </mirrors>
        </settings>
      XML
    end
  end

  describe "run_mvn_dependency_tree_plugin" do
    let(:mirror) do
      Dependabot::Maven::Shared::MavenSettings::Mirror.new(
        id: "dependabot-registry-mirror", url: "https://base.example.test/maven", mirror_of: "central"
      )
    end
    let(:calls) { [] }

    before do
      # spec_helper fakes the scan for every spec; this one tests the real method.
      allow(described_class).to receive(:run_mvn_dependency_tree_plugin).and_call_original
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |command, **kwargs|
        settings_path = command[command.index("-s") + 1]
        calls << { command: command, kwargs: kwargs, settings_path: settings_path,
                   settings: File.read(settings_path) }
        ""
      end
    end

    it "runs in batch mode with generated settings and a bounded timeout" do
      described_class.run_mvn_dependency_tree_plugin(
        "tree.json", mirror: mirror, repository_urls: ["https://one.example.test/maven"]
      )

      call = calls.first
      expect(call[:command]).to include("-B", "-DoutputFile=tree.json", "-DoutputType=json")
      expect(call[:command]).not_to include("--no-transfer-progress", "-ntp")
      expect(call[:kwargs][:timeout]).to eq(Dependabot::CommandHelpers::TIMEOUTS::DEFAULT)
      expect(call[:settings]).to include("<mirrorOf>central</mirrorOf>", "https://one.example.test/maven")
    end

    it "removes the temporary settings file" do
      described_class.run_mvn_dependency_tree_plugin("tree.json")

      expect(File.exist?(calls.first[:settings_path])).to be(false)
    end

    it "uses the proxy environment from the settings" do
      allow(Dependabot::Maven::Shared::MavenSettings).to receive(:proxy_env).and_return("PROXY_HOST" => "proxy")

      described_class.run_mvn_dependency_tree_plugin("tree.json")

      expect(calls.first[:kwargs][:env]).to eq("PROXY_HOST" => "proxy")
      expect(calls.first[:settings]).to include("${env.PROXY_HOST}")
    end

    it "leaves out the proxy block when there is no proxy" do
      allow(Dependabot::Maven::Shared::MavenSettings).to receive(:proxy_env).and_return({})

      described_class.run_mvn_dependency_tree_plugin("tree.json")

      expect(calls.first[:kwargs][:env]).to eq({})
      expect(calls.first[:settings]).not_to include("<proxies>")
    end

    it "raises the subprocess failure and still removes the settings file" do
      settings_path = nil
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |command, **|
        settings_path = command[command.index("-s") + 1]
        raise wrapper_failure("[ERROR] Timed out due to inactivity after 900 seconds")
      end

      expect { described_class.run_mvn_dependency_tree_plugin("tree.json") }
        .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed)
      expect(File.exist?(settings_path)).to be(false)
    end
  end

  describe "handle_wrapper_error" do
    it "raises PrivateSourceAuthenticationFailure on a 401 transfer failure" do
      output = "[ERROR] Could not transfer artifact org.apache.maven:apache-maven:zip:3.9.9 " \
               "from/to central (https://repo.example.com/maven): status code: 401"
      expect do
        described_class.handle_wrapper_error(wrapper_failure(output))
      end.to raise_error(Dependabot::PrivateSourceAuthenticationFailure, /repo\.example\.com/)
    end

    it "raises PrivateSourceAuthenticationFailure on a 403 transfer failure" do
      output = "[ERROR] Could not transfer artifact org.apache.maven:apache-maven:zip:3.9.9 " \
               "from/to central (https://repo.example.com/maven): status code: 403"
      expect do
        described_class.handle_wrapper_error(wrapper_failure(output))
      end.to raise_error(Dependabot::PrivateSourceAuthenticationFailure)
    end

    it "raises DependencyFileNotResolvable when the wrapper plugin cannot be resolved" do
      output = <<~OUTPUT
        [INFO] Scanning for projects...
        [ERROR] Plugin org.apache.maven.plugins:maven-wrapper-plugin:3.3.4 or one of its dependencies could not be resolved: The following artifacts could not be resolved: org.apache.maven.plugins:maven-wrapper-plugin:pom:3.3.4 (absent)
        [ERROR] -> [Help 1]
      OUTPUT
      expect do
        described_class.handle_wrapper_error(wrapper_failure(output))
      end.to raise_error(Dependabot::DependencyFileNotResolvable, /Maven Wrapper plugin/)
    end

    it "raises MisconfiguredTooling surfacing the Maven error for unclassified failures" do
      output = <<~OUTPUT
        [INFO] Scanning for projects...
        [ERROR] Failed to execute goal on project demo: proxy host could not be reached
        [ERROR] -> [Help 1]
      OUTPUT
      error = capture_wrapper_error(output)
      expect(error).to be_a(Dependabot::MisconfiguredTooling)
      expect(error.tool_name).to eq("Maven Wrapper")
      expect(error.tool_message).to include("proxy host could not be reached")
      # Only the [ERROR] lines are surfaced, not the [INFO] noise.
      expect(error.tool_message).not_to include("Scanning for projects")
    end

    it "re-raises the original HelperSubprocessFailed when there are no [ERROR] lines" do
      # Inactivity timeouts and a missing `mvn` executable surface as
      # HelperSubprocessFailed without Maven `[ERROR]` markers. These are not tooling
      # misconfigurations, so the original error is re-raised for normal unknown-error
      # routing rather than serialized as MisconfiguredTooling.
      output = "some unexpected failure without maven error markers"
      expect do
        described_class.handle_wrapper_error(wrapper_failure(output))
      end.to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, /some unexpected failure/)
    end

    it "truncates an overly long error summary" do
      output = "[ERROR] #{'x' * 5_000}"
      error = capture_wrapper_error(output)
      expect(error).to be_a(Dependabot::MisconfiguredTooling)
      expect(error.tool_message.length).to be <= 2_003 # 2000 chars + "..."
      expect(error.tool_message).to end_with("...")
    end

    it "strips ANSI color codes so colored [ERROR] markers are still classified" do
      # Maven can be configured (e.g. `-Dstyle.color=always`) to wrap markers in ANSI
      # escape codes; the summary must still detect and surface the diagnostic.
      output = "[\e[1;34mINFO\e[m] Scanning for projects...\n" \
               "[\e[1;31mERROR\e[m] Failed to execute goal on project demo: proxy host could not be reached\n"
      error = capture_wrapper_error(output)
      expect(error).to be_a(Dependabot::MisconfiguredTooling)
      expect(error.tool_message).to include("proxy host could not be reached")
      expect(error.tool_message).not_to include("\e[")
    end

    it "sanitizes basic-auth credentials from the surfaced summary" do
      output = "[ERROR] Failed to download from https://user:secret@repo.example.com/maven/artifact.jar"
      error = capture_wrapper_error(output)
      expect(error).to be_a(Dependabot::MisconfiguredTooling)
      expect(error.tool_message).not_to include("secret")
      expect(error.tool_message).to include("repo.example.com")
    end
  end

  describe "run_mvnw_wrapper" do
    let(:env) { { "SOME_VAR" => "value" } }

    it "passes an argument vector (not a pre-escaped shell string) to run_shell_command" do
      expect(Dependabot::SharedHelpers).to receive(:run_shell_command) do |cmd, **kwargs|
        expect(cmd).to be_an(Array)
        expect(cmd).to eq(
          [
            "mvn",
            "org.apache.maven.plugins:maven-wrapper-plugin:3.3.4:wrapper",
            "-Dmaven=3.6.3",
            "-Dtype=only-script"
          ]
        )
        # A bounded inactivity timeout is passed explicitly, not left to the 900s DEFAULT.
        expect(kwargs[:timeout]).to eq(Dependabot::CommandHelpers::TIMEOUTS::LONG_RUNNING)
        # No shell escaping should leak into the arguments.
        expect(cmd.join(" ")).not_to include("\\")
        ""
      end

      described_class.run_mvnw_wrapper(
        version: "3.6.3",
        wrapper_plugin_version: "3.3.4",
        env: env,
        distribution_type: "only-script"
      )
    end

    context "with a resolved registry base" do
      it "routes Central through generated settings without replacing project repositories" do
        captured_settings = nil

        expect(Dependabot::SharedHelpers).to receive(:run_shell_command) do |cmd, **_kwargs|
          s_index = cmd.index("-s")
          expect(s_index).not_to be_nil
          settings_path = cmd[s_index + 1]
          captured_settings = File.read(settings_path)
          ""
        end

        described_class.run_mvnw_wrapper(
          version: "3.6.3",
          wrapper_plugin_version: "3.3.4",
          env: env,
          distribution_type: "only-script",
          registry_base: "https://repo.example.test/maven/releases"
        )

        expect(captured_settings).to include("<mirrorOf>central</mirrorOf>")
        expect(captured_settings).to include("<url>https://repo.example.test/maven/releases</url>")
        # The proxy block is retained so auth still flows through the Dependabot proxy.
        expect(captured_settings).to include("${env.PROXY_HOST}")
      end

      it "removes the temporary settings file after the invocation" do
        settings_path = nil

        allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |cmd, **_kwargs|
          settings_path = cmd[cmd.index("-s") + 1]
          ""
        end

        described_class.run_mvnw_wrapper(
          version: "3.6.3",
          wrapper_plugin_version: "3.3.4",
          env: env,
          distribution_type: "only-script",
          registry_base: "https://repo.example.test/maven/releases"
        )

        expect(File.exist?(settings_path)).to be(false)
      end

      it "removes the temporary settings file even when the invocation fails" do
        settings_path = nil

        allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |cmd, **_kwargs|
          settings_path = cmd[cmd.index("-s") + 1]
          raise wrapper_failure("[ERROR] boom")
        end

        expect do
          described_class.run_mvnw_wrapper(
            version: "3.6.3",
            wrapper_plugin_version: "3.3.4",
            env: env,
            distribution_type: "only-script",
            registry_base: "https://repo.example.test/maven/releases"
          )
        end.to raise_error(Dependabot::DependabotError)

        expect(settings_path).not_to be_nil
        expect(File.exist?(settings_path)).to be(false)
      end
    end

    context "without a resolved registry base" do
      it "does not pass -s, leaving the baked Central default settings in place" do
        expect(Dependabot::SharedHelpers).to receive(:run_shell_command) do |cmd, **_kwargs|
          expect(cmd).not_to include("-s")
          ""
        end

        described_class.run_mvnw_wrapper(
          version: "3.6.3",
          wrapper_plugin_version: "3.3.4",
          env: env,
          distribution_type: "only-script"
        )
      end
    end

    it "appends extra_args and forwards a non-'.' cwd" do
      expect(Dependabot::SharedHelpers).to receive(:run_shell_command) do |cmd, **kwargs|
        expect(cmd.last).to eq("-DdistributionUrl=https://example.com/apache-maven-3.6.3-bin.zip")
        expect(kwargs[:cwd]).to eq("subdir")
        expect(kwargs[:env]).to eq(env)
        ""
      end

      described_class.run_mvnw_wrapper(
        version: "3.6.3",
        wrapper_plugin_version: "3.3.4",
        env: env,
        distribution_type: "bin",
        extra_args: ["-DdistributionUrl=https://example.com/apache-maven-3.6.3-bin.zip"],
        cwd: "subdir"
      )
    end

    it "passes cwd as nil when cwd is '.'" do
      expect(Dependabot::SharedHelpers).to receive(:run_shell_command) do |_cmd, **kwargs|
        expect(kwargs[:cwd]).to be_nil
        ""
      end

      described_class.run_mvnw_wrapper(
        version: "3.6.3",
        wrapper_plugin_version: "3.3.4",
        env: env,
        distribution_type: "bin",
        cwd: "."
      )
    end

    context "when the subprocess fails" do
      let(:mvn_output) do
        "[ERROR] Plugin org.apache.maven.plugins:maven-wrapper-plugin:3.3.4 or one of its " \
          "dependencies could not be resolved: absent"
      end

      before do
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_raise(
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(
            message: mvn_output,
            error_context: { command: "mvn ..." }
          )
        )
      end

      it "logs the full Maven output before re-raising" do
        expect(Dependabot.logger).to receive(:warn).with(a_string_including(mvn_output))

        expect do
          described_class.run_mvnw_wrapper(
            version: "3.6.3",
            wrapper_plugin_version: "3.3.4",
            env: env,
            distribution_type: "only-script"
          )
        end.to raise_error(Dependabot::DependencyFileNotResolvable)
      end

      it "re-raises a classified Dependabot error, not the raw HelperSubprocessFailed" do
        # DependencyFileNotResolvable is not a HelperSubprocessFailed, so the updater
        # will surface an actionable error type rather than an opaque SubprocessFailed.
        expect do
          described_class.run_mvnw_wrapper(
            version: "3.6.3",
            wrapper_plugin_version: "3.3.4",
            env: env,
            distribution_type: "only-script"
          )
        end.to raise_error(Dependabot::DependencyFileNotResolvable)
      end
    end
  end
end
