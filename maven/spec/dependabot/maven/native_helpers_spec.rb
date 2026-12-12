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

    it "does not let a blocker warning mask a later authentication failure" do
      output = "[WARNING] Blocked mirror for repositories: [old (http://old.example.com/maven)]\n" \
               "[ERROR] Could not transfer artifact group:artifact:pom:1 from/to private " \
               "(https://private.example.com/maven): status code: 401"
      expect { described_class.handle_wrapper_error(wrapper_failure(output)) }
        .to raise_error(Dependabot::PrivateSourceAuthenticationFailure, /private\.example\.com/)
    end

    it "reports an actionable error when Maven blocks an external HTTP repository" do
      error = wrapper_failure(
        "[ERROR] Blocked mirror for repositories: " \
        "[private (http://repo.example.com/maven, default, releases+snapshots)]"
      )

      expect { described_class.handle_wrapper_error(error) }
        .to raise_error(Dependabot::MisconfiguredTooling) { |raised|
          expect(raised.tool_message).to include("Maven's default HTTP blocker")
          expect(raised.tool_message).to include("HTTPS")
          expect(raised.tool_message).to include("repo.example.com")
        }
    end

    it "reports blocked repositories on fatal lines" do
      error = wrapper_failure("[FATAL] Blocked mirror for repositories: [private (http://repo.example.com/maven)]")

      expect { described_class.handle_wrapper_error(error) }
        .to raise_error(Dependabot::MisconfiguredTooling) { |raised|
          expect(raised.tool_message).to include("Maven's default HTTP blocker")
        }
    end

    it "does not report an HTTP URL from a later diagnostic as the blocked repository" do
      output = "[ERROR] Blocked mirror for repositories: [private (https://repo.example.com/maven)]\n" \
               "[ERROR] Could not transfer artifact from/to other (http://other.example.com/maven)"

      expect { described_class.handle_wrapper_error(wrapper_failure(output)) }
        .to raise_error(Dependabot::MisconfiguredTooling) { |raised|
          expect(raised.tool_message).not_to include("default HTTP blocker")
          expect(raised.tool_message).to include("other.example.com")
        }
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

  it "reports non-parseable Maven POM paths as dependency file errors" do
    error = wrapper_failure(
      "[FATAL] Non-parseable POM /tmp/project/pom.xml: expected closing tag after line 12"
    )

    expect { described_class.handle_wrapper_error(error) }
      .to raise_error(Dependabot::DependencyFileNotResolvable, %r{/tmp/project/pom\.xml})
  end

  it "truncates oversized non-parseable POM diagnostics" do
    error = wrapper_failure(
      "[FATAL] Non-parseable POM /tmp/project/pom.xml: #{'x' * 5_000}"
    )

    expect { described_class.handle_wrapper_error(error) }
      .to raise_error(Dependabot::DependencyFileNotResolvable) { |raised|
        expect(raised.message.length).to eq(2_003)
        expect(raised.message).to end_with("...")
        expect(raised.message).to include("/tmp/project/pom.xml")
      }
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
      it "excludes the resolved registry from the replacement mirror" do
        settings_xml = nil
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |cmd, **_kwargs|
          settings_xml = File.read(cmd[cmd.index("-s") + 1])
          ""
        end

        described_class.run_mvnw_wrapper(
          version: "3.6.3",
          wrapper_plugin_version: "3.3.4",
          env: env,
          distribution_type: "only-script",
          registry_base: "https://resolved.example.test/maven",
          replacement_registry: "https://replacement.example.test/maven"
        )

        settings = Nokogiri::XML(settings_xml)
        mirror_of = settings.at_xpath("/settings/mirrors/mirror/mirrorOf").text.split(",")
        %w(repository pluginRepository).each do |element|
          repository = settings.at_xpath("//#{element}[url='https://resolved.example.test/maven']")
          expect(mirror_of).to include("!#{repository.at_xpath('id').text}")
        end
      end

      it "mirrors external repositories to the replacement registry when configured" do
        settings_xml = nil
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |cmd, **_kwargs|
          settings_xml = File.read(cmd[cmd.index("-s") + 1])
          ""
        end

        described_class.run_mvnw_wrapper(
          version: "3.6.3",
          wrapper_plugin_version: "3.3.4",
          env: env,
          distribution_type: "only-script",
          registry_base: "https://resolved.example.test/maven",
          replacement_registry: "https://replacement.example.test/maven"
        )

        settings = Nokogiri::XML(settings_xml)
        expect(settings.at_xpath("/settings/mirrors/mirror/mirrorOf").text).to eq("external:*,!dependabot-registry-1")
        expect(settings.at_xpath("/settings/mirrors/mirror/url").text).to eq("https://replacement.example.test/maven")
        expect(settings.at_xpath("//pluginRepository/url").text).to eq("https://resolved.example.test/maven")
      end

      it "does not reintroduce public Central as a resolved registry when Central is replaced" do
        settings_xml = nil
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |cmd, **_kwargs|
          settings_xml = File.read(cmd[cmd.index("-s") + 1])
          ""
        end

        described_class.run_mvnw_wrapper(
          version: "3.6.3",
          wrapper_plugin_version: "3.3.4",
          env: env,
          distribution_type: "only-script",
          registry_base: "https://repo.maven.apache.org/maven2",
          replacement_registry: "https://replacement.example.test/maven"
        )

        expect(settings_xml).not_to include("https://repo.maven.apache.org/maven2")
      end

      it "makes the registry available through active Maven settings for reactor models" do
        settings_xml = nil

        expect(Dependabot::SharedHelpers).to receive(:run_shell_command) do |cmd, **_kwargs|
          settings_path = cmd[cmd.index("-s") + 1]
          settings_xml = File.read(settings_path)
          ""
        end

        described_class.run_mvnw_wrapper(
          version: "3.6.3",
          wrapper_plugin_version: "3.3.4",
          env: env,
          distribution_type: "only-script",
          registry_base: "https://repo.example.test/maven/releases"
        )

        settings = Nokogiri::XML(settings_xml)
        expect(settings.at_xpath("/settings/mirrors")).to be_nil
        expect(settings.at_xpath("/settings/activeProfiles/activeProfile").text).to eq("dependabot-registries")
        expect(
          settings.at_xpath(
            "/settings/profiles/profile[ id='dependabot-registries' ]/repositories/repository/url"
          ).text
        ).to eq("https://repo.example.test/maven/releases")
        expect(
          settings.at_xpath(
            "/settings/profiles/profile[ id='dependabot-registries' ]/pluginRepositories/pluginRepository/url"
          ).text
        ).to eq("https://repo.example.test/maven/releases")
      end

      it "includes proxy routing when PROXY_HOST is set" do
        settings_xml = nil
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |cmd, **_kwargs|
          settings_xml = File.read(cmd[cmd.index("-s") + 1])
          ""
        end

        described_class.run_mvnw_wrapper(
          version: "3.6.3",
          wrapper_plugin_version: "3.3.4",
          env: { "PROXY_HOST" => "proxy.example.test" },
          distribution_type: "only-script",
          registry_base: "https://repo.example.test/maven/releases"
        )

        settings = Nokogiri::XML(settings_xml)
        expect(settings.at_xpath("/settings/proxies/proxy/host").text).to eq("${env.PROXY_HOST}")
      end

      it "omits proxy routing when PROXY_HOST is not set" do
        settings_xml = nil
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |cmd, **_kwargs|
          settings_xml = File.read(cmd[cmd.index("-s") + 1])
          ""
        end

        described_class.run_mvnw_wrapper(
          version: "3.6.3",
          wrapper_plugin_version: "3.3.4",
          env: {},
          distribution_type: "only-script",
          registry_base: "https://repo.example.test/maven/releases"
        )

        expect(Nokogiri::XML(settings_xml).at_xpath("/settings/proxies")).to be_nil
      end
    end

    context "without a resolved registry base" do
      it "still mirrors Central when a replacement registry is configured" do
        settings_xml = nil
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |cmd, **_kwargs|
          settings_xml = File.read(cmd[cmd.index("-s") + 1])
          ""
        end

        described_class.run_mvnw_wrapper(
          version: "3.6.3",
          wrapper_plugin_version: "3.3.4",
          env: env,
          distribution_type: "only-script",
          replacement_registry: "https://replacement.example.test/maven"
        )

        settings = Nokogiri::XML(settings_xml)
        expect(settings.at_xpath("/settings/mirrors/mirror/mirrorOf").text).to eq("external:*,!dependabot-registry-1")
        expect(settings.at_xpath("/settings/mirrors/mirror/url").text).to eq("https://replacement.example.test/maven")
      end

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
