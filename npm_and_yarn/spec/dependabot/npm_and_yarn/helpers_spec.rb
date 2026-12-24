# typed: false
# frozen_string_literal: true

# Sorbet cannot resolve nested constants or instance fixtures in loop-generated examples.

require "spec_helper"
require "dependabot/npm_and_yarn/file_parser"
require "dependabot/npm_and_yarn/helpers"
require "dependabot/shared_helpers"
require_relative "../../support/corepack_registry"
require_relative "../../support/node_runtime"

RSpec.describe Dependabot::NpmAndYarn::Helpers do
  context "with a selected Node runtime" do
    before do
      manager = Dependabot::NpmAndYarn::NodeVersionManager.new(["26.x"], preferred_requirement: nil)
      allow(ENV).to receive(:key?).and_call_original
      allow(ENV).to receive(:key?).with("NVM_DIR").and_return(true)
      allow(manager).to receive(:bin_directory).and_return("/home/dependabot/.nvm/versions/node/v26.0.0/bin")
      allow(Dependabot::NpmAndYarn::NodeVersionManager).to receive(:new)
        .with(["26.x"], preferred_requirement: nil).and_return(manager)
      described_class.dependency_files = [
        Dependabot::DependencyFile.new(
          name: "package.json", content: '{"devEngines":{"runtime":{"name":"node","version":"26.x"}}}'
        )
      ]
      allow(described_class).to receive(:setup_yarn_berry)
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_return("26.0.0")
    end

    it "passes the selected runtime and existing environment to every package-manager command" do
      env = { "CUSTOM_VAR" => "preserved", "PATH" => "/custom/bin" }
      selected_env = env.merge(
        "PATH" => "/opt/node-tools:/home/dependabot/.nvm/versions/node/v26.0.0/bin:/custom/bin",
        "DEPENDABOT_PROJECT_NODE" => "/home/dependabot/.nvm/versions/node/v26.0.0/bin/node"
      )

      described_class.run_npm_command("-v", env: env)
      described_class.run_pnpm_command("-v", env: env)
      described_class.run_yarn_command("-v", env: env)
      described_class.npm_version_selector = "11"
      described_class.run_npm_command("-v", env: env)

      expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
        .with("npm -v", fingerprint: "npm -v", output_observer: kind_of(Proc), env: selected_env)
      expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
        .with("pnpm -v", fingerprint: "pnpm -v", env: selected_env)
      expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
        .with("yarn -v", fingerprint: "yarn -v", env: selected_env, stderr_to_stdout: true)
      expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
        .with("corepack npm@11 -v",
              fingerprint: "corepack npm@11 -v",
              output_observer: kind_of(Proc),
              env: selected_env)
      expect(env).to eq("CUSTOM_VAR" => "preserved", "PATH" => "/custom/bin")
    end

    it "reports the selected Node version without changing the native-helper environment" do
      inherited_path = ENV.fetch("PATH")

      expect(described_class.node_version).to eq("26.0.0")
      expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).with(
        "/home/dependabot/.nvm/versions/node/v26.0.0/bin/node -v",
        fingerprint: "node -v",
        env: {
          "PATH" => "/opt/node-tools:/home/dependabot/.nvm/versions/node/v26.0.0/bin:#{inherited_path}",
          "DEPENDABOT_PROJECT_NODE" => "/home/dependabot/.nvm/versions/node/v26.0.0/bin/node"
        }
      )
      expect(ENV.fetch("PATH")).to eq(inherited_path)
    end

    it "does not leak the selected runtime into a subsequent repository without requirements" do
      env = { "CUSTOM_VAR" => "preserved" }
      described_class.node_env(env)
      described_class.dependency_files = [Dependabot::DependencyFile.new(name: "package.json", content: "{}")]

      expect(described_class.node_env(env)).to eq(env)
    end

    it "prefers .nvmrc to .node-version and engines.node" do
      described_class.dependency_files = [
        Dependabot::DependencyFile.new(name: "package.json", content: '{"engines":{"node":"18"}}'),
        Dependabot::DependencyFile.new(name: ".node-version", content: "22"),
        Dependabot::DependencyFile.new(name: ".nvmrc", content: "26.x")
      ]

      expect(described_class.node_env).to include(
        "PATH" => start_with("/opt/node-tools:/home/dependabot/.nvm/versions/node/v26.0.0/bin:")
      )
    end

    it "uses .node-version when there is no .nvmrc" do
      described_class.dependency_files = [
        Dependabot::DependencyFile.new(name: "package.json", content: '{"engines":{"node":"18"}}'),
        Dependabot::DependencyFile.new(name: ".node-version", content: "26.x")
      ]

      expect(described_class.node_env).to include(
        "PATH" => start_with("/opt/node-tools:/home/dependabot/.nvm/versions/node/v26.0.0/bin:")
      )
    end

    it "does not suppress runtime installation failures while reporting the Node version" do
      manager = Dependabot::NpmAndYarn::NodeVersionManager.new(["26.x"], preferred_requirement: nil)
      allow(manager).to receive(:bin_directory).and_raise(
        Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: "Download failed", error_context: {})
      )

      expect { described_class.node_version }
        .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, /Download failed/)
    end
  end

  it "updates the selected runtime when an optional runtime preference changes" do
    allow(ENV).to receive(:key?).and_call_original
    allow(ENV).to receive(:key?).with("NVM_DIR").and_return(true)
    allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
      "node -v", fingerprint: "node -v"
    ).and_return("v24.15.0\n")
    allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
      ["bash", "/opt/node-version-manager", "list"], fingerprint: "nvm ls-remote"
    ).and_return("v22.20.0\nv26.0.0\n")
    %w(22.20.0 26.0.0).each do |version|
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        ["bash", "/opt/node-version-manager", "install", version],
        fingerprint: "nvm install <version>",
        stderr_to_stdout: false
      ).and_return("/home/dependabot/.nvm/versions/node/v#{version}/bin/node\n")
    end
    described_class.dependency_files = [
      Dependabot::DependencyFile.new(
        name: "package.json",
        content: '{"devEngines":{"runtime":{"name":"node","version":"22.x","onFail":"warn"}}}'
      )
    ]
    expect(described_class.node_env).to include(
      "PATH" => start_with("/opt/node-tools:/home/dependabot/.nvm/versions/node/v22.20.0/bin:")
    )
    described_class.dependency_files = [
      Dependabot::DependencyFile.new(
        name: "package.json",
        content: '{"devEngines":{"runtime":{"name":"node","version":"26.x","onFail":"warn"}}}'
      )
    ]
    expect(described_class.node_env).to include(
      "PATH" => start_with("/opt/node-tools:/home/dependabot/.nvm/versions/node/v26.0.0/bin:")
    )
  end

  describe "::activate_npm_version_selector" do
    let(:legacy_files) do
      [Dependabot::DependencyFile.new(name: "package.json", content: "{}", directory: "/legacy")]
    end
    let(:modern_files) do
      [Dependabot::DependencyFile.new(name: "package.json", content: "{}", directory: "/modern")]
    end

    around do |example|
      previous_selector = described_class.npm_version_selector
      previous_legacy_selector = described_class.npm_version_selector_for("/legacy")
      previous_modern_selector = described_class.npm_version_selector_for("/modern")

      begin
        example.run
      ensure
        described_class.npm_version_selector = previous_selector
        described_class.register_npm_version_selector("/legacy", previous_legacy_selector)
        described_class.register_npm_version_selector("/modern", previous_modern_selector)
      end
    end

    it "returns the selector registered for a directory" do
      described_class.register_npm_version_selector("/legacy", "9")

      expect(described_class.npm_version_selector_for("/legacy")).to eq("9")
      expect(described_class.npm_version_selector_for("/modern")).to be_nil
    end

    it "restores the selector registered for each manifest directory" do
      described_class.register_npm_version_selector("/legacy", "9")
      described_class.register_npm_version_selector("/modern", "10")

      described_class.activate_npm_version_selector(legacy_files)
      expect(described_class.npm_version_selector).to eq("9")

      described_class.activate_npm_version_selector(modern_files)
      expect(described_class.npm_version_selector).to eq("10")
    end
  end

  describe "::run_npm_command" do
    after { described_class.npm_version_selector = nil }

    context "when an npm selector is configured" do
      before { described_class.npm_version_selector = "10" }

      it "runs the Corepack-managed npm and passes through the environment" do
        env = { "CUSTOM_VAR" => "custom-value" }

        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "corepack npm@10 install",
          fingerprint: "corepack npm@10 install dependencies",
          output_observer: kind_of(Proc),
          env: env
        ).and_return("")

        described_class.run_npm_command("install", fingerprint: "install dependencies", env: env)

        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).with(
          "corepack npm@10 install",
          fingerprint: "corepack npm@10 install dependencies",
          output_observer: kind_of(Proc),
          env: env
        )
      end
    end

    context "when no npm selector is configured" do
      it "runs the direct npm binary" do
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_return("")

        described_class.run_npm_command("install", fingerprint: "install dependencies")

        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).with(
          "npm install",
          fingerprint: "npm install dependencies",
          output_observer: kind_of(Proc),
          env: nil
        )
      end

      it "allows commands to independently append npm 12 allow flags unless explicitly configured in .npmrc" do
        allow(described_class).to receive(:npm_version)
          .and_return(Dependabot::NpmAndYarn::Version.new("12.2.0"))

        npmrc = Dependabot::DependencyFile.new(name: ".npmrc", content: "allow-git=none\n")
        flags = described_class.npm_allow_flags([npmrc])

        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_return("")

        described_class.run_npm_command(
          "install #{flags.join(' ')}".strip,
          fingerprint: "install #{flags.join(' ')}".strip
        )

        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).with(
          "npm install --allow-remote=all",
          fingerprint: "npm install --allow-remote=all",
          output_observer: kind_of(Proc),
          env: nil
        )
      end
    end
  end

  describe "::run_pnpm_command" do
    after { described_class.dependency_files = [] }

    let(:env) { { "CUSTOM_VAR" => "custom-value" } }
    let(:lockfile_version) { "6.0" }
    let(:manifest) { { "name" => "example" } }
    let(:manifest_content) { manifest.to_json }
    let(:files) do
      [
        Dependabot::DependencyFile.new(name: "package.json", content: manifest_content),
        Dependabot::DependencyFile.new(name: "pnpm-lock.yaml", content: "lockfileVersion: '#{lockfile_version}'\n")
      ]
    end

    before do
      described_class.dependency_files = files
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_return("")
    end

    it "runs pnpm directly and passes through the environment" do
      described_class.dependency_files = []

      described_class.run_pnpm_command("install", fingerprint: "install dependencies", env: env)

      expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).with(
        "pnpm install",
        fingerprint: "pnpm install dependencies",
        env: env
      )
    end

    {
      "6.0" => "8",
      "6.1" => "8",
      "5.4" => "7"
    }.each do |version, major|
      context "when the lockfile is version #{version} and pnpm isn't pinned" do
        let(:lockfile_version) { version }

        it "runs the pnpm #{major} that wrote it, through Corepack" do
          described_class.run_pnpm_command("install", fingerprint: "install dependencies", env: env)

          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).with(
            "corepack pnpm@#{major} install",
            fingerprint: "corepack pnpm@#{major} install dependencies",
            env: env
          )
        end
      end
    end

    context "with an unparseable package.json" do
      let(:manifest_content) { "{" }

      it "reports the manifest that cannot be read for runtime selection" do
        allow(ENV).to receive(:key?).and_call_original
        allow(ENV).to receive(:key?).with("NVM_DIR").and_return(true)

        expect { described_class.run_pnpm_command("install", env: env) }
          .to raise_error(Dependabot::DependencyFileNotParseable)
      end
    end

    context "when the lockfile sits above the job's directory" do
      let(:files) do
        [
          Dependabot::DependencyFile.new(name: "package.json", content: manifest_content),
          Dependabot::DependencyFile.new(
            name: "../../pnpm-lock.yaml",
            content: "lockfileVersion: '#{lockfile_version}'\n"
          )
        ]
      end

      # A `packageManager` pin in that ancestor's package.json is honored by Corepack but is not fetched, so
      # choosing a pnpm for its lockfile could override a pin that cannot be seen.
      it "runs the default pnpm and leaves the choice to Corepack" do
        described_class.run_pnpm_command("install", env: env)

        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
          .with("pnpm install", fingerprint: "pnpm install", env: env)
      end
    end

    context "when the only old lockfile is in a sub-directory" do
      let(:files) do
        [
          Dependabot::DependencyFile.new(name: "package.json", content: manifest_content),
          Dependabot::DependencyFile.new(name: "packages/a/pnpm-lock.yaml", content: "lockfileVersion: '6.0'\n")
        ]
      end

      it "runs the default pnpm, since a command run from here does not use that lockfile" do
        described_class.run_pnpm_command("install", env: env)

        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
          .with("pnpm install", fingerprint: "pnpm install", env: env)
      end
    end

    ["9.0", "5.3"].each do |version|
      context "when the lockfile is version #{version}" do
        let(:lockfile_version) { version }

        it "runs the default pnpm, which reads it or cannot be matched by a supported pnpm" do
          described_class.run_pnpm_command("install", env: env)

          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
            .with("pnpm install", fingerprint: "pnpm install", env: env)
        end
      end
    end

    context "when engines.pnpm does not accept the pnpm in the image" do
      let(:lockfile_version) { "9.0" }
      let(:manifest) { { "name" => "example", "engines" => { "pnpm" => "^9 || ^10" } } }

      it "runs the highest supported pnpm the requirement accepts, through Corepack" do
        described_class.run_pnpm_command("install", env: env)

        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
          .with("corepack pnpm@10 install", fingerprint: "corepack pnpm@10 install", env: env)
      end

      context "when the requirement is an exact version" do
        let(:manifest) { { "name" => "example", "engines" => { "pnpm" => "12.3.4" } } }

        it "runs that version, since no whole major satisfies it" do
          described_class.run_pnpm_command("install", env: env)

          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
            .with("corepack pnpm@12.3.4 install", fingerprint: "corepack pnpm@12.3.4 install", env: env)
        end
      end

      context "when no supported pnpm satisfies the requirement" do
        let(:manifest) { { "name" => "example", "engines" => { "pnpm" => ">=13" } } }

        it "runs the default pnpm, which reports the unsupported engine" do
          described_class.run_pnpm_command("install", env: env)

          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
            .with("pnpm install", fingerprint: "pnpm install", env: env)
        end
      end

      context "when packageManager pins pnpm" do
        let(:manifest) do
          { "name" => "example", "packageManager" => "pnpm@10.11.0", "engines" => { "pnpm" => "^9 || ^10" } }
        end

        it "leaves the pinned version to Corepack" do
          described_class.run_pnpm_command("install", env: env)

          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
            .with("pnpm install", fingerprint: "pnpm install", env: env)
        end
      end

      context "when the lockfile needs an older pnpm" do
        let(:lockfile_version) { "6.0" }

        it "runs the pnpm that reads the lockfile, which pnpm reports as an unsupported engine" do
          described_class.run_pnpm_command("install", env: env)

          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
            .with("corepack pnpm@8 install", fingerprint: "corepack pnpm@8 install", env: env)
        end
      end
    end

    context "when engines.pnpm accepts the pnpm in the image" do
      let(:lockfile_version) { "9.0" }
      let(:manifest) { { "name" => "example", "engines" => { "pnpm" => ">=9" } } }

      it "runs the default pnpm" do
        described_class.run_pnpm_command("install", env: env)

        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
          .with("pnpm install", fingerprint: "pnpm install", env: env)
      end

      context "when the requirement cannot be parsed" do
        let(:manifest) { { "name" => "example", "engines" => { "pnpm" => "use npm" } } }

        it "runs the default pnpm" do
          described_class.run_pnpm_command("install", env: env)

          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
            .with("pnpm install", fingerprint: "pnpm install", env: env)
        end
      end
    end

    context "when packageManager pins pnpm" do
      let(:manifest) { { "name" => "example", "packageManager" => "pnpm@8.15.9" } }

      it "leaves the pinned version to Corepack" do
        described_class.run_pnpm_command("install", env: env)

        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
          .with("pnpm install", fingerprint: "pnpm install", env: env)
      end

      context "with a replaces-base registry" do
        let(:integrity_keys) do
          JSON.generate("npm" => [{ "keyid" => "SHA256:test", "key" => "test-key" }] * 2)
        end

        before do
          allow(ENV).to receive(:key?).and_call_original
          allow(ENV).to receive(:key?).with("COREPACK_INTEGRITY_KEYS").and_return(false)
          described_class.credentials = [
            Dependabot::Credential.new(
              "type" => "npm_registry",
              "registry" => "registry.example.com",
              "token" => "secret-token",
              "replaces-base" => true
            )
          ]
          stub_request(:get, %r{/-/npm/v1/keys\z})
            .to_return(status: 200, body: JSON.generate("keys" => [{ "keyid" => "SHA256:test", "key" => "test-key" }]))
          Dependabot::NpmAndYarn::RegistryHelper.instance_variable_set(:@integrity_keys_cache, {})
        end

        after do
          described_class.credentials = []
          Dependabot::NpmAndYarn::RegistryHelper.instance_variable_set(:@integrity_keys_cache, {})
        end

        # pnpm's launcher verifies the native binary it downloads against COREPACK_INTEGRITY_KEYS.
        it "passes the registry's integrity keys to the pinned pnpm" do
          described_class.run_pnpm_command("install", env: env)

          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).with(
            "pnpm install",
            fingerprint: "pnpm install",
            env: env.merge("COREPACK_INTEGRITY_KEYS" => integrity_keys)
          )
        end

        it "preserves process-level integrity keys" do
          stub_const("ENV", ENV.to_hash.merge("COREPACK_INTEGRITY_KEYS" => "operator-provided-keys"))
          expect(described_class).not_to receive(:build_corepack_env_variables)

          described_class.run_pnpm_command("install", env: env)

          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).with(
            "pnpm install",
            fingerprint: "pnpm install",
            env: env
          )
        end

        it "does not build registry keys when the pnpm environment already defines integrity keys" do
          pnpm_env = env.merge("COREPACK_INTEGRITY_KEYS" => "caller-provided-keys")
          expect(described_class).not_to receive(:build_corepack_env_variables)

          described_class.run_pnpm_command("install", env: pnpm_env)

          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).with(
            "pnpm install",
            fingerprint: "pnpm install",
            env: pnpm_env
          )
        end

        it "passes the registry's integrity keys to the pinned pnpm version probe" do
          allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_return("8.15.9\n")

          expect(described_class.pnpm_version!).to eq(Dependabot::NpmAndYarn::Version.new("8.15.9"))
          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).with(
            "pnpm -v",
            fingerprint: "pnpm -v",
            env: { "COREPACK_INTEGRITY_KEYS" => integrity_keys }
          )
        end
      end

      # The registry stays with pnpm's config, which the updater writes, and Corepack keeps its default.
      context "when the committed .npmrc names a registry" do
        let(:files) do
          [
            Dependabot::DependencyFile.new(name: "package.json", content: manifest_content),
            Dependabot::DependencyFile.new(name: ".npmrc", content: "registry=https://npm.internal.example.com\n")
          ]
        end

        before { described_class.credentials = [] }

        it "does not pass that registry to pnpm or Corepack" do
          described_class.run_pnpm_command("install", env: env)

          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
            .with("pnpm install", fingerprint: "pnpm install", env: env)
        end
      end
    end

    context "without a pnpm lockfile" do
      let(:files) { [Dependabot::DependencyFile.new(name: "package.json", content: manifest_content)] }

      it "runs the default pnpm" do
        described_class.run_pnpm_command("install", env: env)

        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
          .with("pnpm install", fingerprint: "pnpm install", env: env)
      end
    end
  end

  describe "::run_yarn_command" do
    it "runs yarn directly and passes through the environment" do
      env = { "CUSTOM_VAR" => "custom-value" }
      allow(described_class).to receive(:setup_yarn_berry)

      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "yarn install",
        fingerprint: "yarn install dependencies",
        env: env,
        stderr_to_stdout: true
      ).and_return("")

      described_class.run_yarn_command("install", fingerprint: "install dependencies", env: env)

      expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).with(
        "yarn install",
        fingerprint: "yarn install dependencies",
        env: env,
        stderr_to_stdout: true
      )
    end
  end

  describe "::npm_version" do
    before { described_class.npm_version_selector = "10" }
    after { described_class.npm_version_selector = nil }

    it "returns the Corepack-managed npm version" do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
        .with("corepack npm@10 -v", fingerprint: "corepack npm@10 -v", env: nil)
        .and_return("10.9.4\n")

      expect(described_class.npm_version).to eq(Dependabot::NpmAndYarn::Version.new("10.9.4"))
      expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
        .with("corepack npm@10 -v", fingerprint: "corepack npm@10 -v", env: nil)
    end

    it "returns nil when the local npm version cannot be determined" do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_raise(StandardError, "missing npm")

      expect(described_class.npm_version).to be_nil
    end
  end

  describe "::npm_version without an active selector" do
    before { described_class.npm_version_selector = nil }

    it "checks the local npm binary directly instead of Corepack's unqualified default" do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
        .with("npm -v", fingerprint: "npm -v", stderr_to_stdout: false)
        .and_return("12.2.0\n")

      expect(described_class.npm_version).to eq(Dependabot::NpmAndYarn::Version.new("12.2.0"))
      expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
        .with("npm -v", fingerprint: "npm -v", stderr_to_stdout: false)
    end
  end

  describe "::command_observer" do
    %w(eallowgit eallowremote etarget e404 err_invalid_auth).each do |scenario|
      it "ignores the npm 12 #{scenario} error" do
        expect(described_class.command_observer(fixture("npm_errors", "npm12", "#{scenario}.txt"))).to eq({})
      end
    end
  end

  describe "::npm_major_for_node" do
    {
      "18.17.1" => 10, "18.20.8" => 10, "20.10.0" => 10, "20.18.0" => 11, "22.8.0" => 10,
      "22.12.0" => 11, "22.22.2" => 12, "24.14.0" => 11, "24.15.0" => 12, "26.0.0" => 12,
      "18.16.0" => 9, "16.20.0" => 9, "14.17.0" => 9, "16.0.0" => 8, "14.16.0" => 8
    }.each do |node, npm|
      it "selects npm #{npm} for Node.js #{node}" do
        expect(described_class.npm_major_for_node(12, node)).to eq(npm)
      end
    end

    it "never selects a newer major than requested" do
      expect(described_class.npm_major_for_node(11, "26.0.0")).to eq(11)
    end

    it "keeps the requested major when the Node.js version is unknown" do
      expect(described_class.npm_major_for_node(12, nil)).to eq(12)
    end

    it "leaves majors older than npm 9 unchanged" do
      expect(described_class.npm_major_for_node(8, "14.0.0")).to eq(8)
    end
  end

  describe "::npm_version_numeric" do
    it "caps the lockfile's npm major by the given Node.js version" do
      lockfile = Dependabot::DependencyFile.new(name: "package-lock.json", content: '{"lockfileVersion": 3}')
      expect(described_class.npm_version_numeric(lockfile, node_version: "18.17.1")).to eq(10)
    end

    it "uses npm 11 for npm-shrinkwrap.json" do
      lockfile = Dependabot::DependencyFile.new(name: "npm-shrinkwrap.json", content: '{"lockfileVersion": 3}')
      expect(described_class.npm_version_numeric(lockfile)).to eq(11)
    end

    context "with a package-lock.json" do
      it "returns 12 for lockfileVersion 3" do
        lockfile = Dependabot::DependencyFile.new(
          name: "package-lock.json",
          content: '{"lockfileVersion": 3}'
        )
        expect(described_class.npm_version_numeric(lockfile)).to eq(12)
      end

      it "returns 8 for lockfileVersion 2" do
        lockfile = Dependabot::DependencyFile.new(
          name: "package-lock.json",
          content: '{"lockfileVersion": 2}'
        )
        expect(described_class.npm_version_numeric(lockfile)).to eq(8)
      end

      it "returns 12 for lockfileVersion 1" do
        lockfile = Dependabot::DependencyFile.new(
          name: "package-lock.json",
          content: '{"lockfileVersion": 1}'
        )
        # npm_version_numeric returns NPM_DEFAULT_VERSION (12) for lockfileVersion 1 (npm 6)
        expect(described_class.npm_version_numeric(lockfile)).to eq(12)
      end
    end
  end

  describe "::npmrc_configured_setting" do
    let(:npmrc_file) do
      Dependabot::DependencyFile.new(
        name: ".npmrc",
        content: <<~NPMRC
          # Comments
          allow-git=none
          allow-remote = all ; inline comment
          other-setting="custom_val"
        NPMRC
      )
    end

    it "extracts the value for a configured setting" do
      expect(described_class.npmrc_configured_setting("allow-git", [npmrc_file])).to eq("none")
      expect(described_class.npmrc_configured_setting("allow-remote", [npmrc_file])).to eq("all")
      expect(described_class.npmrc_configured_setting("other-setting", [npmrc_file])).to eq("custom_val")
    end

    it "takes the last occurrence when a setting appears multiple times" do
      duplicate_file = Dependabot::DependencyFile.new(
        name: ".npmrc",
        content: "allow-git=all\nallow-git=none\n"
      )
      expect(described_class.npmrc_configured_setting("allow-git", [duplicate_file])).to eq("none")
    end

    it "returns nil when the setting is not configured" do
      expect(described_class.npmrc_configured_setting("allow-scripts", [npmrc_file])).to be_nil
    end

    it "returns nil when no .npmrc file is present" do
      expect(described_class.npmrc_configured_setting("allow-git", [])).to be_nil
      expect(described_class.npmrc_configured_setting("allow-git", nil)).to be_nil
    end
  end

  describe "::npm_allow_flags" do
    context "when running npm 12 or higher" do
      before do
        allow(described_class).to receive(:npm_version)
          .and_return(Dependabot::NpmAndYarn::Version.new("12.2.0"))
      end

      it "returns both --allow-git=all and --allow-remote=all by default" do
        expect(described_class.npm_allow_flags([])).to eq(["--allow-git=all", "--allow-remote=all"])
      end

      it "omits --allow-git when allow-git is explicitly set in .npmrc" do
        files = [Dependabot::DependencyFile.new(name: ".npmrc", content: "allow-git=none\n")]
        expect(described_class.npm_allow_flags(files)).to eq(["--allow-remote=all"])
      end

      it "omits --allow-remote when allow-remote is explicitly set in .npmrc" do
        files = [Dependabot::DependencyFile.new(name: ".npmrc", content: "allow-remote=none\n")]
        expect(described_class.npm_allow_flags(files)).to eq(["--allow-git=all"])
      end

      it "omits both flags for a project fixture whose .npmrc sets both policies" do
        files = project_dependency_files("npm8/npmrc_allow_policies")
        expect(described_class.npm_allow_flags(files)).to be_empty
      end

      it "omits both flags when both allow-git and allow-remote are explicitly set in .npmrc" do
        files = [Dependabot::DependencyFile.new(name: ".npmrc", content: "allow-git=none\nallow-remote=none\n")]
        expect(described_class.npm_allow_flags(files)).to be_empty
      end
    end

    context "when running npm 11 or lower" do
      before do
        allow(described_class).to receive(:npm_version)
          .and_return(Dependabot::NpmAndYarn::Version.new("11.17.0"))
      end

      it "returns an empty array" do
        expect(described_class.npm_allow_flags([])).to be_empty
      end
    end

    context "when npm version cannot be determined" do
      before do
        allow(described_class).to receive(:npm_version).and_return(nil)
      end

      it "returns an empty array" do
        expect(described_class.npm_allow_flags([])).to be_empty
      end
    end
  end

  describe "::pnpm_indirect_dependency_names" do
    it "reads the package from pnpm 11's single-line error" do
      message = "ERR_PNPM_UPDATE_VERSION_ON_INDIRECT_DEP  \"accepts\" (requested \"1.3.5\") is not a direct dependency"

      expect(described_class.pnpm_indirect_dependency_names(message)).to eq(["accepts"])
    end

    it "reads the package from pnpm 12's bordered error" do
      message = fixture("pnpm_errors", "pnpm12", "update_version_on_indirect_dep.txt")

      expect(described_class.pnpm_indirect_dependency_names(message)).to eq(["accepts"])
    end

    it "reads a package whose request pnpm 12 wrapped onto the next line" do
      message = <<~MSG
        Error: ERR_PNPM_UPDATE_VERSION_ON_INDIRECT_DEP

          × updating dependencies
          ╰─▶ "@some-scope/a-package-with-a-very-long-name-that-forces-a-wrap-here"
              (requested "1.3.5") is not a direct dependency, so the requested
              version cannot be recorded.
      MSG

      expect(described_class.pnpm_indirect_dependency_names(message))
        .to eq(["@some-scope/a-package-with-a-very-long-name-that-forces-a-wrap-here"])
    end

    it "returns an empty array for any other error" do
      message = "Error: ERR_PNPM_FETCH_401\n\n  × installing dependencies\n  ╰─▶ Unauthorized"

      expect(described_class.pnpm_indirect_dependency_names(message)).to eq([])
    end
  end

  describe "::local_package_manager_version" do
    it "ignores npm's Node.js compatibility warning before the version" do
      output = "npm warn cli npm v12.2.0 does not support Node.js v20.20.2. " \
               "This version of npm supports the following node versions: `^22.22.2 || ^24.15.0 || >=26.0.0`. " \
               "You can find the latest version at https://nodejs.org/.\n12.2.0\n"
      allow(described_class).to receive(:node_env).and_return(nil)
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
        .with("npm -v", fingerprint: "npm -v", stderr_to_stdout: false)
        .and_return(output)

      expect(described_class.local_package_manager_version("npm")).to eq("12.2.0")
    end

    it "parses stdout when stderr contains a warning split across reads" do
      script = '$stderr.write("Warning: " + ("x" * 131_072)); puts "12.2.0"'
      allow(described_class).to receive(:node_env).and_return(nil)
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
        .with("npm -v", any_args)
        .and_wrap_original do |run_command, _command, **options|
          run_command.call([RbConfig.ruby, "-e", script], **options)
        end

      expect(described_class.local_package_manager_version("npm")).to eq("12.2.0")
    end
  end

  describe "::version_from_output" do
    it "returns the version when it is the only output" do
      expect(described_class.version_from_output("12.10.1\n")).to eq("12.10.1")
    end

    it "skips a download message and warnings printed before the version" do
      output = "Downloading the pnpm 12.10.1 binary for linux-x64...\n[WARN] A warning\n12.10.1\n"

      expect(described_class.version_from_output(output)).to eq("12.10.1")
    end

    it "keeps a pre-release suffix" do
      expect(described_class.version_from_output("12.0.0-rc.1\n")).to eq("12.0.0-rc.1")
    end

    it "does not take a version mentioned inside a notice printed after the version" do
      output = "12.10.1\nUpdate available: 12.11.0 (run `corepack install -g pnpm@12.11.0`)\n"

      expect(described_class.version_from_output(output)).to eq("12.10.1")
    end

    it "returns the trimmed output when no line is a version" do
      expect(described_class.version_from_output(" something else \n")).to eq("something else")
    end
  end

  describe "::pnpm_version" do
    after { described_class.dependency_files = [] }

    it "returns the version of the pnpm that will run" do
      described_class.dependency_files = []
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
        .with("pnpm -v", fingerprint: "pnpm -v", env: nil)
        .and_return("10.16.0\n")

      expect(described_class.pnpm_version).to eq(Dependabot::NpmAndYarn::Version.new("10.16.0"))
    end

    it "returns the matching pnpm's version when the lockfile is older than the default pnpm reads" do
      described_class.dependency_files = [
        Dependabot::DependencyFile.new(name: "package.json", content: "{}"),
        Dependabot::DependencyFile.new(name: "pnpm-lock.yaml", content: "lockfileVersion: '6.0'\n")
      ]
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
        .with("corepack pnpm@8 -v", fingerprint: "corepack pnpm@8 -v", env: nil)
        .and_return("8.15.9\n")

      expect(described_class.pnpm_version).to eq(Dependabot::NpmAndYarn::Version.new("8.15.9"))
    end

    it "ignores output printed before the version" do
      described_class.dependency_files = []
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
        .with("pnpm -v", fingerprint: "pnpm -v", env: nil)
        .and_return("Downloading the pnpm 12.10.1 binary for linux-x64...\n[WARN] A warning\n12.10.1\n")

      expect(described_class.pnpm_version).to eq(Dependabot::NpmAndYarn::Version.new("12.10.1"))
    end

    it "tries again when the first attempt fails" do
      described_class.dependency_files = []
      calls = 0
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do
        calls += 1
        raise "pnpm is not ready yet" if calls == 1

        "12.10.1\n"
      end

      expect(described_class.pnpm_version).to eq(Dependabot::NpmAndYarn::Version.new("12.10.1"))
      expect(calls).to eq(2)
    end

    it "raises the error of the last attempt from pnpm_version!" do
      described_class.dependency_files = []
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_raise(StandardError, "download failed")

      expect { described_class.pnpm_version! }.to raise_error(StandardError, "download failed")
      expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).twice
    end

    ["", " \n\t"].each do |output|
      it "retries blank output #{output.inspect} before accepting a version" do
        described_class.dependency_files = []
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_return(output, "12.10.1\n")

        expect(described_class.pnpm_version!).to eq(Dependabot::NpmAndYarn::Version.new("12.10.1"))
        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).twice
      end
    end

    it "rejects persistently blank output rather than treating it as version zero" do
      described_class.dependency_files = []
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_return(" \n")

      expect { described_class.pnpm_version! }.to raise_error(ArgumentError, /empty version/)
      expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).twice
    end

    it "returns nil when the pnpm version cannot be determined" do
      described_class.dependency_files = []
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_raise(StandardError, "missing pnpm")

      expect(described_class.pnpm_version).to be_nil
      expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).twice
    end
  end

  describe "::dependencies_with_all_versions_metadata" do
    let(:foo_a) do
      Dependabot::Dependency.new(
        name: "foo",
        version: "0.0.1",
        requirements: [{
          requirement: "^0.0.1",
          file: "package.json",
          groups: nil,
          source: nil
        }],
        package_manager: "npm_and_yarn"
      )
    end

    let(:foo_b) do
      Dependabot::Dependency.new(
        name: "foo",
        version: "0.0.2",
        requirements: [{
          requirement: "^0.0.1",
          file: "package-lock.json",
          groups: ["dependencies"],
          source: { type: "registry", url: "https://registry.npmjs.org" }
        }],
        package_manager: "npm_and_yarn"
      )
    end

    let(:foo_c) do
      Dependabot::Dependency.new(
        name: "foo",
        version: "0.0.3",
        requirements: [{
          requirement: "^0.0.3",
          file: "package-lock.json",
          groups: ["dependencies"],
          source: { type: "registry", url: "https://registry.npmjs.org" }
        }],
        package_manager: "npm_and_yarn"
      )
    end

    let(:bar_a) do
      Dependabot::Dependency.new(
        name: "bar",
        version: "0.2.1",
        requirements: [{
          requirement: "^0.2.1",
          file: "package.json",
          groups: ["dependencies"],
          source: nil
        }],
        package_manager: "npm_and_yarn"
      )
    end

    let(:bar_b) do
      Dependabot::Dependency.new(
        name: "bar",
        version: "0.2.2",
        requirements: [{
          requirement: "^0.2.1",
          file: "package-lock.json",
          groups: ["dependencies"],
          source: { type: "registry", url: "https://registry.npmjs.org" }
        }],
        package_manager: "npm_and_yarn"
      )
    end

    let(:bar_c) do
      Dependabot::Dependency.new(
        name: "bar",
        version: "0.2.3",
        requirements: [{
          requirement: "^0.2.3",
          file: "package-lock.json",
          groups: ["dependencies"],
          source: { type: "registry", url: "https://registry.npmjs.org" }
        }],
        package_manager: "npm_and_yarn"
      )
    end

    context "when dependencies in set already have :all_versions metadata" do
      it "returns flattened list of dependencies populated with :all_versions metadata" do
        dependency_set = Dependabot::FileParsers::Base::DependencySet.new
        dependency_set << foo_a << bar_a << foo_c << bar_c << foo_b << bar_b

        expect(described_class.dependencies_with_all_versions_metadata(dependency_set)).to eq(
          [
            Dependabot::Dependency.new(
              name: "foo",
              version: "0.0.1",
              requirements: (foo_a.requirements + foo_c.requirements + foo_b.requirements).uniq,
              package_manager: "npm_and_yarn",
              metadata: { all_versions: [foo_a, foo_c, foo_b] }
            ),
            Dependabot::Dependency.new(
              name: "bar",
              version: "0.2.1",
              requirements: (bar_a.requirements + bar_c.requirements + bar_b.requirements).uniq,
              package_manager: "npm_and_yarn",
              metadata: { all_versions: [bar_a, bar_c, bar_b] }
            )
          ]
        )
      end

      it "correctly merges existing metadata into new metadata" do
        dependency_set = Dependabot::FileParsers::Base::DependencySet.new
        dependency_set << foo_a
        dependency_set << Dependabot::Dependency.new(
          name: "foo",
          version: "0.0.3",
          requirements: (foo_c.requirements + foo_b.requirements).uniq,
          package_manager: "npm_and_yarn",
          metadata: { all_versions: [foo_c, foo_b] }
        )
        dependency_set << bar_c
        dependency_set << bar_b
        dependency_set << Dependabot::Dependency.new(
          name: "bar",
          version: "0.2.1",
          requirements: bar_a.requirements,
          package_manager: "npm_and_yarn",
          metadata: { all_versions: [bar_a] }
        )

        expect(described_class.dependencies_with_all_versions_metadata(dependency_set)).to eq(
          [
            Dependabot::Dependency.new(
              name: "foo",
              version: "0.0.1",
              requirements: (foo_a.requirements + foo_c.requirements + foo_b.requirements).uniq,
              package_manager: "npm_and_yarn",
              metadata: { all_versions: [foo_a, foo_c, foo_b] }
            ),
            Dependabot::Dependency.new(
              name: "bar",
              version: "0.2.1",
              requirements: (bar_c.requirements + bar_b.requirements + bar_a.requirements).uniq,
              package_manager: "npm_and_yarn",
              metadata: { all_versions: [bar_c, bar_b, bar_a] }
            )
          ]
        )
      end
    end
  end

  describe "::package_manager_install" do
    it "runs the correct corepack install command" do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_return("7.0.0/n")
      expect(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "corepack install npm@7.0.0 --global --cache-only",
        fingerprint: "corepack install <name>@<version> --global --cache-only",
        env: {}
      )
      described_class.package_manager_install("npm", "7.0.0")
    end

    it "retries once with COREPACK_INTEGRITY_KEYS when corepack signature verification fails" do
      env = { "COREPACK_NPM_REGISTRY" => "https://packages.example.com/artifactory/api/npm/npm" }

      expect(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "corepack install npm@11.9.0 --global --cache-only",
        fingerprint: "corepack install <name>@<version> --global --cache-only",
        env: env
      ).ordered.and_raise(
        StandardError.new("Internal Error: No compatible signature found in package metadata")
      )

      expect(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "corepack install npm@11.9.0 --global --cache-only",
        fingerprint: "corepack install <name>@<version> --global --cache-only",
        env: env.merge("COREPACK_INTEGRITY_KEYS" => "")
      ).ordered.and_return("")

      described_class.package_manager_install("npm", "11.9.0", env: env)
    end
  end

  describe "::package_manager_activate" do
    it "runs the correct corepack prepare command" do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_return("7.0.0/n")
      expect(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "corepack prepare npm@7.0.0 --activate",
        fingerprint: "corepack prepare <name>@<version> --activate",
        env: {}
      )
      described_class.package_manager_activate("npm", "7.0.0")
    end

    it "retries once with COREPACK_INTEGRITY_KEYS when corepack signature verification fails" do
      env = { "COREPACK_NPM_REGISTRY" => "https://packages.example.com/artifactory/api/npm/npm" }

      expect(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "corepack prepare npm@11.9.0 --activate",
        fingerprint: "corepack prepare <name>@<version> --activate",
        env: env
      ).ordered.and_raise(
        StandardError.new(
          "Preparing npm@11.9.0 for immediate activation...\n" \
          "Internal Error: No compatible signature found in package metadata"
        )
      )

      expect(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "corepack prepare npm@11.9.0 --activate",
        fingerprint: "corepack prepare <name>@<version> --activate",
        env: env.merge("COREPACK_INTEGRITY_KEYS" => "")
      ).ordered.and_return("Preparing npm@11.9.0 for immediate activation...")

      expect(described_class.package_manager_activate("npm", "11.9.0", env: env))
        .to eq("Preparing npm@11.9.0 for immediate activation...")
    end
  end

  describe "::yarn_major_version" do
    subject(:yarn_major_version) { described_class.yarn_major_version }

    before do
      allow(described_class).to receive(:run_single_yarn_command)
        .with("--version", stderr_to_stdout: false)
        .and_return(output)
    end

    context "when Node prints a warning before the version" do
      let(:output) do
        "(node:1851) [UNDICI-EHPA] Warning: EnvHttpProxyAgent is experimental, " \
          "expect them to change at any time.\n" \
          "(Use `node --trace-warnings ...` to show where the warning was created)\n4.17.1\n"
      end

      it { is_expected.to eq(4) }
    end

    context "when Node prints a warning after a prerelease version" do
      let(:output) { "3.0.0-rc.1\n(node:1851) Warning: Experimental feature\n" }

      it { is_expected.to eq(3) }
    end

    context "when no valid version is printed" do
      let(:output) { "(node:1851) Warning: Experimental feature\nnot-a-version\n" }

      it "raises rather than guessing a major version" do
        expect { yarn_major_version }.to raise_error(ArgumentError, /did not contain a version/)
      end
    end

    context "when only a Corepack download notice containing a version is printed" do
      let(:output) { "! Corepack is about to download https://repo.yarnpkg.com/4.17.1/packages/yarnpkg-cli/bin/yarn.js\n" }

      it "raises rather than extracting the version from the notice" do
        expect { yarn_major_version }.to raise_error(ArgumentError, /did not contain a version/)
      end
    end

    context "when the version command prints no stdout" do
      let(:output) { "" }

      it "raises rather than treating an empty version as zero" do
        expect { yarn_major_version }.to raise_error(ArgumentError, /did not contain a version/)
      end
    end
  end

  describe "Yarn version detection" do
    it "parses stdout when stderr contains a warning split across reads" do
      # Fill the stderr pipe with an unterminated line so merged output would put the version mid-line.
      script = '$stderr.write("Warning: " + ("x" * 131_072)); puts "4.17.1"'
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
        .with("yarn --version", any_args)
        .and_wrap_original do |run_command, _command, **options|
          run_command.call([RbConfig.ruby, "-e", script], **options)
        end

      expect(described_class.yarn_major_version).to eq(4)
      expect(described_class.yarn_berry_supports_minimal_age_gate?).to be(true)
    ensure
      Thread.current[:npm_and_yarn_package_manager_versions] = nil
    end
  end

  describe "::package_manager_version" do
    context "when the project pins Yarn 4" do
      let(:node_version) { "16.13.0" }
      let(:node_requirement) { node_version.split(".").first }
      let(:node_directory) { "/home/dependabot/.nvm/versions/node/v#{node_version}/bin" }

      around do |example|
        previous_manager = Thread.current[:npm_and_yarn_node_version_manager]
        Thread.current[:npm_and_yarn_node_version_manager] = nil
        example.run
      ensure
        Thread.current[:npm_and_yarn_node_version_manager] = previous_manager
      end

      before do
        allow(ENV).to receive(:key?).and_call_original
        allow(ENV).to receive(:key?).with("NVM_DIR").and_return(true)
        manager = instance_double(Dependabot::NpmAndYarn::NodeVersionManager, bin_directory: node_directory)
        allow(Dependabot::NpmAndYarn::NodeVersionManager).to receive(:new).and_return(manager)

        manifest = fixture("projects", "corepack", "yarn4_node16", "package.json").sub(
          '"node": "16"',
          %("node": "#{node_requirement}")
        )
        described_class.dependency_files = [
          Dependabot::DependencyFile.new(name: "package.json", content: manifest)
        ]
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_call_original
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "#{node_directory}/node -v", fingerprint: "node -v"
        ).and_return("v#{node_version}\n")
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "corepack yarn -v", fingerprint: "corepack yarn -v", env: anything
        ).and_return("4.18.0\n")
      end

      it "uses the bundled Node when the selected project Node is too old" do
        described_class.package_manager_version("yarn")

        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).with(
          "corepack yarn -v", fingerprint: "corepack yarn -v", env: nil
        )
      end

      context "with a compatible project Node" do
        let(:node_version) { "18.12.0" }

        it "keeps the selected project Node" do
          described_class.package_manager_version("yarn")

          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).with(
            "corepack yarn -v",
            fingerprint: "corepack yarn -v",
            env: include(
              "PATH" => start_with("/opt/node-tools:#{node_directory}:"),
              "DEPENDABOT_PROJECT_NODE" => "#{node_directory}/node"
            )
          )
        end
      end

      context "with Node 12" do
        let(:node_version) { "12.22.12" }

        it "uses the bundled Node instead of invoking Yarn 4 with an incompatible runtime" do
          described_class.package_manager_version("yarn")

          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).with(
            "corepack yarn -v", fingerprint: "corepack yarn -v", env: nil
          )
        end
      end
    end

    it "retrieves the correct package manager version" do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "corepack npm -v",
        fingerprint: "corepack npm -v",
        env: nil
      ).and_return("7.0.0-alpha\n")
      expect(described_class.package_manager_version("npm")).to eq("7.0.0-alpha")
    end

    it "ignores corepack download progress printed before the version" do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "corepack pnpm -v",
        fingerprint: "corepack pnpm -v",
        env: nil
      ).and_return("Downloading the pnpm 12.10.1 binary for linux-x64...\n12.10.1\n")

      expect(described_class.package_manager_version("pnpm")).to eq("12.10.1")
    end

    it "records the version for subprocess error context" do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "corepack pnpm@8 -v",
        fingerprint: "corepack pnpm@8 -v",
        env: nil
      ).and_return("8.15.9\n")

      described_class.package_manager_version("pnpm@8")

      expect(described_class.package_manager_version_for("pnpm@8")).to eq("8.15.9")
    ensure
      Thread.current[:npm_and_yarn_package_manager_versions] = nil
    end

    it "does not record output that only starts with a version" do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "corepack pnpm@8 -v",
        fingerprint: "corepack pnpm@8 -v",
        env: nil
      ).and_return("8.15.9 warning: https://user:token@npm.example.com/private\n")

      described_class.package_manager_version("pnpm@8")

      expect(described_class.package_manager_version_for("pnpm@8")).to be_nil
    ensure
      Thread.current[:npm_and_yarn_package_manager_versions] = nil
    end

    it "records a version printed by an in-project version command" do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "yarn --version",
        fingerprint: "yarn --version",
        env: nil,
        stderr_to_stdout: false
      ).and_return("3.6.4\n")

      described_class.yarn_major_version

      expect(described_class.package_manager_version_for("yarn")).to eq("3.6.4")
    ensure
      Thread.current[:npm_and_yarn_package_manager_versions] = nil
    end

    it "passes env through to the corepack version command" do
      env = { "COREPACK_NPM_REGISTRY" => "https://packages.example.com/artifactory/api/npm/npm" }

      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "corepack npm -v",
        fingerprint: "corepack npm -v",
        env: env
      ).and_return("11.9.0\n")

      expect(described_class.package_manager_version("npm", env: env)).to eq("11.9.0")
    end
  end

  describe "::package_manager_run_command" do
    it "executes the correct command for the package manager" do
      expect(described_class).to receive(:package_manager_run_command).with("npm", "install")

      described_class.package_manager_run_command("npm", "install")
    end

    it "retries once with COREPACK_INTEGRITY_KEYS when corepack signature verification fails" do
      env = {
        "COREPACK_NPM_REGISTRY" => "https://packages.example.com/artifactory/api/npm/npm",
        "npm_config_registry" => "https://packages.example.com/artifactory/api/npm/npm",
        "registry" => "https://packages.example.com/artifactory/api/npm/npm"
      }

      first_error = StandardError.new(
        "Preparing npm@11.9.0 for immediate activation...\n" \
        "Internal Error: No compatible signature found in package metadata"
      )

      expect(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "corepack npm -v",
        fingerprint: "corepack npm -v",
        env: env
      ).ordered.and_raise(first_error)

      expect(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "corepack npm -v",
        fingerprint: "corepack npm -v",
        env: env.merge("COREPACK_INTEGRITY_KEYS" => "")
      ).ordered.and_return("11.9.0\n")

      expect(described_class.package_manager_run_command("npm", "-v", env: env)).to eq("11.9.0")
    end

    it "fails closed without retrying when merged COREPACK_INTEGRITY_KEYS are present" do
      merged_keys = JSON.generate("npm" => [{ "keyid" => "SHA256:merged", "key" => "abc" }])
      env = {
        "COREPACK_NPM_REGISTRY" => "https://packages.example.com/artifactory/api/npm/npm",
        "COREPACK_INTEGRITY_KEYS" => merged_keys
      }
      error = StandardError.new("Internal Error: No compatible signature found in package metadata")

      # Only one attempt: with merged keys already set we never disable verification.
      expect(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "corepack npm -v",
        fingerprint: "corepack npm -v",
        env: env
      ).once.and_raise(error)

      expect do
        described_class.package_manager_run_command("npm", "-v", env: env)
      end.to raise_error(StandardError, /No compatible signature found in package metadata/)
    end

    it "does not retry for signature errors when no private registry env is configured" do
      error = StandardError.new("Internal Error: No compatible signature found in package metadata")

      expect(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "corepack npm -v",
        fingerprint: "corepack npm -v",
        env: nil
      ).once.and_raise(error)

      expect do
        described_class.package_manager_run_command("npm", "-v")
      end.to raise_error(StandardError, /No compatible signature found in package metadata/)
    end

    it "does not retry for signature errors when the configured registry is npmjs" do
      env = {
        "COREPACK_NPM_REGISTRY" => "https://registry.npmjs.org/"
      }
      error = StandardError.new("Internal Error: No compatible signature found in package metadata")

      expect(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "corepack npm -v",
        fingerprint: "corepack npm -v",
        env: env
      ).once.and_raise(error)

      expect do
        described_class.package_manager_run_command("npm", "-v", env: env)
      end.to raise_error(StandardError, /No compatible signature found in package metadata/)
    end
  end

  describe "::package_manager_run_command raise registry error" do
    let(:error_message) do
      "\e[91m➤\e[39m YN0035: │ \e[38;5;166m@sample-group-name/\e[39m\e[38;5;173msample-package-name\e[39m" \
        "\e[38;5;111m@\e[39m\e[38;5;111mnpm:1.0.2\e[39m: The remote server failed to provide the requested resource\n" \
        "\e[91m➤\e[39m YN0035: │   \e[38;5;111mResponse Code\e[39m: \e[38;5;220m404\e[39m (Not Found)\n" \
        "\e[91m➤\e[39m YN0035: │   \e[38;5;111mRequest Method\e[39m: GET\n"
    end

    it "raises RegistryError when the error message includes Response Code 404" do
      error = StandardError.new(error_message)

      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_raise(error)

      expect do
        described_class.package_manager_run_command("yarn", "up -R serve-static --mode=update-lockfile")
      end.to raise_error(Dependabot::RegistryError, "The remote server failed to provide the requested resource")
    end
  end

  describe "::install" do
    before do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
    end

    context "when corepack succeeds" do
      it "installs, activates, and retrieves the version of the package manager" do
        # Mock for `package_manager_activate("npm", "8.0.0")`
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "corepack prepare npm@8.0.0 --activate",
          fingerprint: "corepack prepare <name>@<version> --activate",
          env: {}
        ).and_return("Preparing npm@8.0.0 for immediate activation...")

        # Mock for `package_manager_version("npm")`
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "corepack npm -v",
          fingerprint: "corepack npm -v",
          env: {}
        ).and_return("8.0.0")

        # Log expectations
        expect(Dependabot.logger).to receive(:info).with("Installing \"npm@8.0.0\"")
        expect(Dependabot.logger).to receive(:info).with("npm@8.0.0 successfully installed.")
        expect(Dependabot.logger).to receive(:info).with("Activating currently installed version of npm: 8.0.0")
        expect(Dependabot.logger).to receive(:info).with("Fetching version for package manager: npm")
        expect(Dependabot.logger).to receive(:info).with("Installed version of npm: 8.0.0")

        # Test the result
        result = described_class.install("npm", "8.0.0")
        expect(result).to eq("8.0.0")
      end
    end

    context "when corepack fails with unexpected output" do
      it "falls back to the local package manager" do
        # Mock for `package_manager_activate("npm", "8.0.0")` (raises an error)
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "corepack prepare npm@8.0.0 --activate",
          fingerprint: "corepack prepare <name>@<version> --activate",
          env: {}
        ).and_raise(StandardError, "Unexpected error")

        # Mock for `local_package_manager_version("npm")`
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "npm -v",
          fingerprint: "npm -v",
          stderr_to_stdout: false
        ).and_return("10.8.2")

        # Mock for `package_manager_activate("npm", "10.8.2")`
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "corepack prepare npm@10.8.2 --activate",
          fingerprint: "corepack prepare <name>@<version> --activate",
          env: {}
        ).and_return("")

        # Mock for `package_manager_version("npm")`
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "corepack npm -v",
          fingerprint: "corepack npm -v",
          env: {}
        ).and_return("10.8.2")

        # Log expectations
        expect(Dependabot.logger).to receive(:info).with("Installing \"npm@8.0.0\"")
        allow(Dependabot.logger).to receive(:error)
        expect(Dependabot.logger).to receive(:error).with(
          "Error activating npm@8.0.0: Unexpected error"
        )
        expect(Dependabot.logger).to receive(:info).with(
          "Falling back to activate the currently installed version of npm."
        )
        expect(Dependabot.logger).to receive(:info).with("Activating currently installed version of npm: 10.8.2")
        expect(Dependabot.logger).to receive(:info).with("Fetching version for package manager: npm")
        expect(Dependabot.logger).to receive(:info).with("Installed version of npm: 10.8.2")

        # Test the result
        result = described_class.install("npm", "8.0.0")
        expect(result).to eq("10.8.2")
      end
    end

    context "when corepack fails with an error" do
      it "falls back to the local package manager" do
        # Mock for `package_manager_activate("npm", "8.0.0")` (raises an error)
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "corepack prepare npm@8.0.0 --activate",
          fingerprint: "corepack prepare <name>@<version> --activate",
          env: {}
        ).and_raise(StandardError, "Corepack failed")

        # Mock for `package_manager_activate("npm", "10.8.2")`
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "corepack prepare npm@10.8.2 --activate",
          fingerprint: "corepack prepare <name>@<version> --activate",
          env: {}
        ).and_return("Preparing npm@10.8.2 for immediate activation...")

        # Mock for `local_package_manager_version("npm")`
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "npm -v",
          fingerprint: "npm -v",
          stderr_to_stdout: false
        ).and_return("10.8.2")

        # Mock for `package_manager_version("npm")`
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "corepack npm -v",
          fingerprint: "corepack npm -v",
          env: {}
        ).and_return("10.8.2")

        # Log expectations
        expect(Dependabot.logger).to receive(:info).with("Installing \"npm@8.0.0\"")
        allow(Dependabot.logger).to receive(:error)
        expect(Dependabot.logger).to receive(:error).with("Error activating npm@8.0.0: Corepack failed")
        expect(Dependabot.logger).to receive(:info).with(
          "Falling back to activate the currently installed version of npm."
        )
        expect(Dependabot.logger).to receive(:info).with("Activating currently installed version of npm: 10.8.2")
        expect(Dependabot.logger).to receive(:info).with("Fetching version for package manager: npm")
        expect(Dependabot.logger).to receive(:info).with("Installed version of npm: 10.8.2")

        # Test the result
        result = described_class.install("npm", "8.0.0")
        expect(result).to eq("10.8.2")
      end
    end

    context "when corepack fails with private registry and falls back" do
      let(:private_registry_env) do
        {
          "COREPACK_NPM_REGISTRY" => "https://packages.example.com/artifactory/api/npm/npm",
          "npm_config_registry" => "https://packages.example.com/artifactory/api/npm/npm",
          "registry" => "https://packages.example.com/artifactory/api/npm/npm"
        }
      end

      it "retries activation with COREPACK_INTEGRITY_KEYS disabled instead of falling back" do
        retry_env = private_registry_env.merge("COREPACK_INTEGRITY_KEYS" => "")

        # First call: corepack prepare npm@10.0.0 --activate WITH private registry env
        # Fails with signature error (Artifactory strips signatures from its version endpoint)
        expect(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "corepack prepare npm@10.0.0 --activate",
          fingerprint: "corepack prepare <name>@<version> --activate",
          env: private_registry_env
        ).ordered.and_raise(
          StandardError,
          "Preparing npm@10.0.0 for immediate activation...\n" \
          "Internal Error: No compatible signature found in package metadata"
        )

        # Retry: same command with signature verification disabled succeeds
        expect(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "corepack prepare npm@10.0.0 --activate",
          fingerprint: "corepack prepare <name>@<version> --activate",
          env: retry_env
        ).ordered.and_return("Preparing npm@10.0.0 for immediate activation...")

        # package_manager_version after successful activation
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "corepack npm -v",
          fingerprint: "corepack npm -v",
          env: private_registry_env
        ).and_return("10.0.0")

        # It must not fall back to the locally installed npm version
        expect(Dependabot::SharedHelpers).not_to receive(:run_shell_command).with("npm -v", any_args)

        result = described_class.install("npm", "10.0.0", env: private_registry_env)
        expect(result).to eq("10.0.0")
      end

      it "passes private registry env vars to fallback on unexpected output" do
        # First call returns unexpected output (no exception, but missing "immediate activation...")
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "corepack prepare npm@10.0.0 --activate",
          fingerprint: "corepack prepare <name>@<version> --activate",
          env: private_registry_env
        ).and_return("Some unexpected corepack output")

        # Fallback: npm -v returns the container's installed version
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "npm -v",
          fingerprint: "npm -v",
          stderr_to_stdout: false
        ).and_return("11.9.0")

        # Fallback must use the same private registry env vars
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "corepack prepare npm@11.9.0 --activate",
          fingerprint: "corepack prepare <name>@<version> --activate",
          env: private_registry_env
        ).and_return("Preparing npm@11.9.0 for immediate activation...")

        # package_manager_version after fallback
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
          "corepack npm -v",
          fingerprint: "corepack npm -v",
          env: private_registry_env
        ).and_return("11.9.0")

        # Log expectations
        expect(Dependabot.logger).to receive(:info).with("Installing \"npm@10.0.0\"")
        expect(Dependabot.logger).to receive(:error).with(
          "Corepack installation output unexpected: Some unexpected corepack output"
        )
        expect(Dependabot.logger).to receive(:info).with(
          "Falling back to activate the currently installed version of npm."
        )
        expect(Dependabot.logger).to receive(:info).with(
          "Activating currently installed version of npm: 11.9.0"
        )
        expect(Dependabot.logger).to receive(:info).with("Fetching version for package manager: npm")
        expect(Dependabot.logger).to receive(:info).with("Installed version of npm: 11.9.0")

        result = described_class.install("npm", "10.0.0", env: private_registry_env)
        expect(result).to eq("11.9.0")

        # Verify the fallback call received the private registry env
        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).with(
          "corepack prepare npm@11.9.0 --activate",
          fingerprint: "corepack prepare <name>@<version> --activate",
          env: private_registry_env
        )

        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).with(
          "corepack npm -v",
          fingerprint: "corepack npm -v",
          env: private_registry_env
        )
      end
    end
  end

  describe "::parse_npm8?" do
    let(:lockfile_with_v3) do
      Dependabot::DependencyFile.new(name: "package-lock.json", content: { lockfileVersion: 3 }.to_json)
    end
    let(:lockfile_with_v2) do
      Dependabot::DependencyFile.new(name: "package-lock.json", content: { lockfileVersion: 2 }.to_json)
    end
    let(:lockfile_with_v1) do
      Dependabot::DependencyFile.new(name: "package-lock.json", content: { lockfileVersion: 1 }.to_json)
    end
    let(:empty_lockfile) { Dependabot::DependencyFile.new(name: "package-lock.json", content: "") }
    let(:nil_lockfile) { nil }

    it "returns true if lockfileVersion is 3 or higher" do
      expect(described_class.parse_npm8?(lockfile_with_v3)).to be true
    end

    it "returns true if lockfileVersion is 2" do
      expect(described_class.parse_npm8?(lockfile_with_v2)).to be true
    end

    it "returns false if lockfileVersion is 1" do
      expect(described_class.parse_npm8?(lockfile_with_v1)).to be false
    end

    it "returns true if lockfile is empty" do
      expect(described_class.parse_npm8?(empty_lockfile)).to be true
    end

    it "returns true if lockfile is nil" do
      expect(described_class.parse_npm8?(nil_lockfile)).to be true
    end
  end

  describe "subprocess error context" do
    let(:files) { [] }
    let(:failure) do
      Dependabot::SharedHelpers::HelperSubprocessFailed.new(
        message: "request to https://npm.example.com/private-pkg failed",
        error_context: { command: "secret command line", fingerprint: "fingerprint" }
      )
    end

    before do
      described_class.dependency_files = files
      described_class.credentials = []
      described_class.register_package_manager_version("npm", "10.9.2")
      described_class.register_package_manager_version("pnpm@8", "8.15.9")
      described_class.register_package_manager_version("yarn", "4.5.0")
      allow(described_class).to receive(:setup_yarn_berry)
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_raise(failure)
    end

    after do
      described_class.dependency_files = []
      described_class.credentials = []
      Thread.current[:npm_and_yarn_package_manager_versions] = nil
    end

    def context_for
      yield
      raise "expected a subprocess failure"
    rescue Dependabot::SharedHelpers::HelperSubprocessFailed => e
      expect(e).to be(failure)
      Dependabot::ErrorReportContext.build(error: e)
    end

    context "when npm fails with a private registry configured" do
      let(:files) do
        [Dependabot::DependencyFile.new(name: ".npmrc", content: "registry=https://npm.example.com/org/path/\n")]
      end

      it "attaches the subcommand, version and registry host, but no command line or URL" do
        context = context_for { described_class.run_npm_command("install --ignore-scripts private-pkg@1.0.0") }

        expect(context).to include(
          "command-name" => "npm install",
          "package-manager-version" => "10.9.2",
          "registry-host" => "npm.example.com"
        )
        expect(context.values.flatten.join(" ")).not_to match(%r{private-pkg|--ignore-scripts|/org/path|secret})
      end
    end

    context "when pnpm runs through a major-only Corepack selector" do
      it "reports the version read for the same selector" do
        context = context_for { described_class.package_manager_run_command("pnpm@8", "update left-pad") }

        expect(context).to include("command-name" => "pnpm update", "package-manager-version" => "8.15.9")
      end

      it "omits the version when none was read for that selector" do
        context = context_for { described_class.package_manager_run_command("pnpm@7", "update left-pad") }

        expect(context).not_to have_key("package-manager-version")
      end
    end

    it "omits a version recorded for another project" do
      described_class.dependency_files = [
        Dependabot::DependencyFile.new(name: "package.json", content: "{}", directory: "/other")
      ]

      context = context_for { described_class.run_npm_command("install") }

      expect(context).not_to have_key("package-manager-version")
    end

    it "omits a version recorded in another working directory" do
      context = Dir.mktmpdir { |dir| Dir.chdir(dir) { context_for { described_class.run_npm_command("install") } } }

      expect(context).not_to have_key("package-manager-version")
    end

    it "reports an exact Corepack selector as the version" do
      context = context_for { described_class.package_manager_run_command("npm@10.8.2", "install") }

      expect(context).to include("command-name" => "npm install", "package-manager-version" => "10.8.2")
    end

    context "when a Yarn command fails with YN0001" do
      let(:failure) do
        Dependabot::SharedHelpers::HelperSubprocessFailed.new(
          message: "YN0001: │ Error: left-pad@npm:9.9.9: No candidates found",
          error_context: { command: "yarn up left-pad@9.9.9", fingerprint: "yarn up" }
        )
      end

      it "attaches the Yarn version and the default registry host" do
        context = context_for { described_class.run_yarn_command("up left-pad@9.9.9") }

        expect(context).to include(
          "command-name" => "yarn up",
          "package-manager-version" => "4.5.0",
          "registry-host" => "registry.npmjs.org"
        )
      end
    end

    it "reports only the package manager for a command that isn't allowlisted" do
      context = context_for { described_class.run_pnpm_command("--secret-flag value") }

      expect(context).to include("command-name" => "pnpm")
    end

    it "re-raises the original failure when building the context fails" do
      allow(Dependabot::NpmAndYarn::SubprocessErrorContext).to receive(:attach).and_raise(TypeError)

      expect { described_class.run_npm_command("install") }.to raise_error(failure)
    end
  end

  describe "::run_node_command" do
    it "executes the correct node command and returns the output" do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "node --version",
        fingerprint: "node --version"
      ).and_return("v16.13.1")

      expect(described_class.run_node_command("--version", fingerprint: "--version")).to eq("v16.13.1")
    end

    it "executes the node command with a custom fingerprint" do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "node -e 'console.log(\"Hello World\")'",
        fingerprint: "node custom_fingerprint"
      ).and_return("Hello World")

      expect(
        described_class.run_node_command(
          "-e 'console.log(\"Hello World\")'",
          fingerprint: "custom_fingerprint"
        )
      ).to eq("Hello World")
    end

    it "raises an error if the node command fails" do
      error_context = {
        command: "node invalid_command",
        fingerprint: "node invalid_command"
      }

      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "node invalid_command",
        fingerprint: "node invalid_command"
      ).and_raise(
        Dependabot::SharedHelpers::HelperSubprocessFailed.new(
          message: "Command failed",
          error_context: error_context
        )
      )

      expect { described_class.run_node_command("invalid_command", fingerprint: "invalid_command") }
        .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, /Command failed/)
    end
  end

  describe "::node_version" do
    it "returns the correct Node.js version" do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "node -v",
        fingerprint: "node -v"
      ).and_return("v16.13.1")
      allow(Dependabot.logger).to receive(:info)

      expect(described_class.node_version).to eq("16.13.1")
      expect(Dependabot.logger).to have_received(:info).with("Using node version: 16.13.1")
    end

    it "raises an error if the Node.js version command fails" do
      error_context = {
        command: "node -v",
        fingerprint: "node -v"
      }

      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).with(
        "node -v",
        fingerprint: "node -v"
      ).and_raise(
        Dependabot::SharedHelpers::HelperSubprocessFailed.new(
          message: "Error running node command",
          error_context: error_context
        )
      )

      expect(described_class.node_version).to be_nil
    end
  end

  describe "credential handling for corepack" do
    let(:credentials) do
      [
        Dependabot::Credential.new(
          "type" => "npm_registry",
          "registry" => "jfrogghdemo.jfrog.io/artifactory/api/npm/npm-virtual",
          "token" => "test-token-123",
          "replaces-base" => true
        )
      ]
    end

    let(:npmrc_file) do
      Dependabot::DependencyFile.new(
        name: ".npmrc",
        content: "registry=https://jfrogghdemo.jfrog.io/artifactory/api/npm/npm-virtual\n"
      )
    end

    let(:dependency_files) { [npmrc_file] }

    before do
      described_class.dependency_files = dependency_files
      described_class.credentials = credentials
      # Building env for a replaces-base registry fetches Corepack signing keys.
      # Stub the endpoints so these examples stay hermetic and don't hit the network.
      stub_request(:get, %r{/-/npm/v1/keys\z})
        .to_return(
          status: 200,
          body: JSON.generate("keys" => [{ "keyid" => "SHA256:test", "key" => "test-key" }])
        )
      # Ensure a fresh integrity-keys cache so the stubs are exercised each example.
      Dependabot::NpmAndYarn::RegistryHelper.instance_variable_set(:@integrity_keys_cache, {})
    end

    after do
      described_class.dependency_files = []
      described_class.credentials = []
      # Clear fake keys so they don't leak into later randomized specs.
      Dependabot::NpmAndYarn::RegistryHelper.instance_variable_set(:@integrity_keys_cache, {})
    end

    describe ".build_corepack_env_variables" do
      it "builds environment variables from credentials with only registry" do
        env = described_class.send(:build_corepack_env_variables)

        expect(env).not_to be_nil
        expect(env["COREPACK_NPM_REGISTRY"]).to eq("https://jfrogghdemo.jfrog.io/artifactory/api/npm/npm-virtual")
        expect(env["npm_config_registry"]).to eq("https://jfrogghdemo.jfrog.io/artifactory/api/npm/npm-virtual")
        expect(env["registry"]).to eq("https://jfrogghdemo.jfrog.io/artifactory/api/npm/npm-virtual")
        expect(env["COREPACK_NPM_TOKEN"]).to eq("test-token-123")
      end

      context "when dependency_files is empty" do
        before { described_class.dependency_files = [] }

        it "still builds env from credentials if present" do
          env = described_class.send(:build_corepack_env_variables)
          # Registry helper can still find registry from credentials even without files
          expect(env).not_to be_nil
          expect(env["COREPACK_NPM_REGISTRY"]).to eq("https://jfrogghdemo.jfrog.io/artifactory/api/npm/npm-virtual")
          expect(env["npm_config_registry"]).to eq("https://jfrogghdemo.jfrog.io/artifactory/api/npm/npm-virtual")
          expect(env["registry"]).to eq("https://jfrogghdemo.jfrog.io/artifactory/api/npm/npm-virtual")
        end
      end

      context "when credentials is empty" do
        before { described_class.credentials = [] }

        it "still finds registry from .npmrc file" do
          env = described_class.send(:build_corepack_env_variables)
          # Can still extract registry from .npmrc even without credentials
          expect(env).not_to be_nil
          expect(env["COREPACK_NPM_REGISTRY"]).to eq("https://jfrogghdemo.jfrog.io/artifactory/api/npm/npm-virtual")
          expect(env["npm_config_registry"]).to eq("https://jfrogghdemo.jfrog.io/artifactory/api/npm/npm-virtual")
          expect(env["registry"]).to eq("https://jfrogghdemo.jfrog.io/artifactory/api/npm/npm-virtual")
        end
      end

      context "with non-replaces-base credential" do
        let(:credentials) do
          [
            Dependabot::Credential.new(
              "type" => "npm_registry",
              "registry" => "registry.npmjs.org",
              "token" => "npm-token"
            )
          ]
        end

        it "returns env with registry from .npmrc" do
          env = described_class.send(:build_corepack_env_variables)

          # Returns env based on .npmrc content since credential doesn't replace base
          expect(env).not_to be_nil
          expect(env["COREPACK_NPM_REGISTRY"]).to eq("https://jfrogghdemo.jfrog.io/artifactory/api/npm/npm-virtual")
          expect(env["npm_config_registry"]).to eq("https://jfrogghdemo.jfrog.io/artifactory/api/npm/npm-virtual")
          expect(env["registry"]).to eq("https://jfrogghdemo.jfrog.io/artifactory/api/npm/npm-virtual")
        end
      end

      context "with replaces-base credential" do
        let(:credentials) do
          [
            Dependabot::Credential.new(
              "type" => "npm_registry",
              "registry" => "custom.registry.com",
              "token" => "custom-token",
              "replaces-base" => true
            )
          ]
        end

        it "builds env variables for replaces-base registry without token" do
          env = described_class.send(:build_corepack_env_variables)

          expect(env).not_to be_nil
          expect(env["COREPACK_NPM_REGISTRY"]).to eq("https://custom.registry.com")
          expect(env["npm_config_registry"]).to eq("https://custom.registry.com")
          expect(env["registry"]).to eq("https://custom.registry.com")
          expect(env["COREPACK_NPM_TOKEN"]).to eq("custom-token")
        end
      end
    end

    describe ".merge_corepack_env" do
      it "merges corepack env with provided env" do
        original_env = { "PATH" => "/usr/bin", "NODE_ENV" => "test" }

        # Stub build_corepack_env_variables to return known values
        allow(described_class).to receive(:build_corepack_env_variables).and_return(
          {
            "COREPACK_NPM_REGISTRY" => "https://test.registry.com",
            "npm_config_registry" => "https://test.registry.com",
            "registry" => "https://test.registry.com",
            "COREPACK_NPM_TOKEN" => "test-token"
          }
        )

        merged = described_class.send(:merge_corepack_env, original_env)

        expect(merged["PATH"]).to eq("/usr/bin")
        expect(merged["NODE_ENV"]).to eq("test")
        expect(merged["COREPACK_NPM_REGISTRY"]).to eq("https://test.registry.com")
        expect(merged["npm_config_registry"]).to eq("https://test.registry.com")
        expect(merged["registry"]).to eq("https://test.registry.com")
        expect(merged["COREPACK_NPM_TOKEN"]).to eq("test-token")
      end

      it "returns original env when corepack env is nil" do
        original_env = { "PATH" => "/usr/bin" }

        allow(described_class).to receive(:build_corepack_env_variables).and_return(nil)

        merged = described_class.send(:merge_corepack_env, original_env)

        expect(merged).to eq(original_env)
      end

      it "returns original env when corepack env is empty" do
        original_env = { "PATH" => "/usr/bin" }

        allow(described_class).to receive(:build_corepack_env_variables).and_return({})

        merged = described_class.send(:merge_corepack_env, original_env)

        expect(merged).to eq(original_env)
      end

      it "returns corepack env when original env is nil" do
        corepack_env = {
          "COREPACK_NPM_REGISTRY" => "https://test.registry.com",
          "npm_config_registry" => "https://test.registry.com",
          "registry" => "https://test.registry.com",
          "COREPACK_NPM_TOKEN" => "test-token"
        }

        allow(described_class).to receive(:build_corepack_env_variables).and_return(corepack_env)

        merged = described_class.send(:merge_corepack_env, nil)

        expect(merged).to eq(corepack_env)
      end

      it "prefers provided env over corepack env for duplicate keys" do
        original_env = { "COREPACK_NPM_TOKEN" => "override-token" }

        allow(described_class).to receive(:build_corepack_env_variables).and_return(
          { "COREPACK_NPM_TOKEN" => "default-token" }
        )

        merged = described_class.send(:merge_corepack_env, original_env)

        expect(merged["COREPACK_NPM_TOKEN"]).to eq("override-token")
      end
    end

    describe "thread-local storage" do
      it "isolates dependency_files across threads" do
        thread1_files = [npmrc_file]
        thread2_files = [Dependabot::DependencyFile.new(name: "other.npmrc", content: "")]

        results = {}

        threads = [
          Thread.new do
            described_class.dependency_files = thread1_files
            sleep 0.01
            results[:thread1] = described_class.dependency_files
          end,
          Thread.new do
            described_class.dependency_files = thread2_files
            sleep 0.01
            results[:thread2] = described_class.dependency_files
          end
        ]

        threads.each(&:join)

        expect(results[:thread1]).to eq(thread1_files)
        expect(results[:thread2]).to eq(thread2_files)
      end

      it "isolates credentials across threads" do
        thread1_creds = credentials
        thread2_creds = [Dependabot::Credential.new("type" => "git_source")]

        results = {}

        threads = [
          Thread.new do
            described_class.credentials = thread1_creds
            sleep 0.01
            results[:thread1] = described_class.credentials
          end,
          Thread.new do
            described_class.credentials = thread2_creds
            sleep 0.01
            results[:thread2] = described_class.credentials
          end
        ]

        threads.each(&:join)

        expect(results[:thread1]).to eq(thread1_creds)
        expect(results[:thread2]).to eq(thread2_creds)
      end
    end
  end

  describe "::yarn_berry_supports_minimal_age_gate?" do
    context "when Node prints warnings around a supported Yarn version" do
      it "recognizes support without logging a detection warning" do
        output = "(node:2196) [UNDICI-EHPA] Warning: EnvHttpProxyAgent is experimental, " \
                 "expect them to change at any time.\n" \
                 "(Use `node --trace-warnings ...` to show where the warning was created)\n" \
                 "4.17.1\n(node:2196) Warning: Experimental feature\n"
        allow(described_class).to receive(:run_single_yarn_command)
          .with("--version", stderr_to_stdout: false)
          .and_return(output)
        expect(Dependabot.logger).not_to receive(:warn)

        expect(described_class.yarn_berry_supports_minimal_age_gate?).to be(true)
      end
    end

    context "when Node prints a warning before an unsupported Yarn version" do
      it "logs the parsed version and returns false" do
        output = "(node:2196) Warning: Experimental feature\n4.9.2\n"
        allow(described_class).to receive(:run_single_yarn_command)
          .with("--version", stderr_to_stdout: false)
          .and_return(output)
        expect(Dependabot.logger).to receive(:info)
          .with(a_string_including("Yarn 4.9.2").and(including("does not support npmMinimalAgeGate")))

        expect(described_class.yarn_berry_supports_minimal_age_gate?).to be(false)
      end
    end

    context "when no valid version is printed" do
      it "logs a detection warning and returns false" do
        allow(described_class).to receive(:run_single_yarn_command)
          .with("--version", stderr_to_stdout: false)
          .and_return("not-a-version")
        expect(Dependabot.logger).to receive(:warn).with(a_string_including("did not contain a version"))

        expect(described_class.yarn_berry_supports_minimal_age_gate?).to be(false)
      end
    end

    context "when only a Corepack download notice containing a supported version is printed" do
      it "logs a detection warning and returns false" do
        allow(described_class).to receive(:run_single_yarn_command)
          .with("--version", stderr_to_stdout: false)
          .and_return("! Corepack is about to download https://repo.yarnpkg.com/4.17.1/packages/yarnpkg-cli/bin/yarn.js\n")
        expect(Dependabot.logger).to receive(:warn).with(a_string_including("did not contain a version"))

        expect(described_class.yarn_berry_supports_minimal_age_gate?).to be(false)
      end
    end

    context "when the version command prints no stdout" do
      it "logs a detection warning and returns false" do
        allow(described_class).to receive(:run_single_yarn_command)
          .with("--version", stderr_to_stdout: false)
          .and_return("")
        expect(Dependabot.logger).to receive(:warn).with(a_string_including("did not contain a version"))

        expect(described_class.yarn_berry_supports_minimal_age_gate?).to be(false)
      end
    end

    context "when Yarn version is >= 4.10.0" do
      it "logs version and support decision, returns true" do
        allow(described_class).to receive(:run_single_yarn_command)
          .with("--version", stderr_to_stdout: false)
          .and_return("4.10.0")
        expect(Dependabot.logger).to receive(:info)
          .with(a_string_including("Yarn 4.10.0").and(including("supports npmMinimalAgeGate")))
        expect(described_class.yarn_berry_supports_minimal_age_gate?).to be(true)
      end
    end

    context "when Yarn version is < 4.10.0" do
      it "logs version and no-support decision, returns false" do
        allow(described_class).to receive(:run_single_yarn_command)
          .with("--version", stderr_to_stdout: false)
          .and_return("4.9.2")
        expect(Dependabot.logger).to receive(:info)
          .with(a_string_including("Yarn 4.9.2").and(including("does not support npmMinimalAgeGate")))
        expect(described_class.yarn_berry_supports_minimal_age_gate?).to be(false)
      end
    end

    context "when the version command raises an error" do
      it "logs a warning and returns false" do
        allow(described_class).to receive(:run_single_yarn_command)
          .with("--version", stderr_to_stdout: false)
          .and_raise(StandardError, "command failed")
        expect(Dependabot.logger).to receive(:warn).with(a_string_including("command failed"))
        expect(described_class.yarn_berry_supports_minimal_age_gate?).to be(false)
      end

      it "warns that a configured gate may still block security updates" do
        allow(described_class).to receive(:run_single_yarn_command)
          .with("--version", stderr_to_stdout: false)
          .and_raise(StandardError, "command failed")
        expect(Dependabot.logger).to receive(:warn)
          .with(a_string_including("may still block security updates"))
        described_class.yarn_berry_supports_minimal_age_gate?
      end
    end
  end

  describe "::higher_release_age_gate" do
    it "returns the cooldown when no user gate is configured" do
      expect(described_class.higher_release_age_gate(7, nil)).to eq(7)
    end

    it "returns nil when the cooldown is nil" do
      expect(described_class.higher_release_age_gate(nil, 10)).to be_nil
    end

    it "returns nil when the cooldown is zero" do
      expect(described_class.higher_release_age_gate(0, nil)).to be_nil
    end

    it "returns nil when the cooldown is negative" do
      expect(described_class.higher_release_age_gate(-5, nil)).to be_nil
    end

    it "overrides with the cooldown when it exceeds the user gate" do
      expect(described_class.higher_release_age_gate(14, 7)).to eq(14)
    end

    it "leaves the user gate untouched when it is equal or longer" do
      expect(described_class.higher_release_age_gate(7, 7)).to be_nil
      expect(described_class.higher_release_age_gate(7, 30)).to be_nil
    end

    it "never overrides a non-numeric (Float::INFINITY) user gate" do
      expect(described_class.higher_release_age_gate(10_000, Float::INFINITY)).to be_nil
    end
  end

  describe "::max_configured_release_age" do
    def file(name, content)
      Dependabot::DependencyFile.new(name: name, content: content)
    end

    let(:npmrc_setting) do
      described_class::ReleaseAgeGateSetting.new(filename: ".npmrc", key: "min-release-age", separator: "=")
    end
    let(:pnpm_settings) do
      [
        described_class::ReleaseAgeGateSetting.new(
          filename: "pnpm-workspace.yaml", key: "minimumReleaseAge", separator: ":"
        ),
        described_class::ReleaseAgeGateSetting.new(
          filename: ".npmrc", key: "minimum-release-age", separator: "="
        )
      ]
    end

    it "returns nil when no file matches a setting" do
      files = [file("package.json", "{}")]
      expect(described_class.max_configured_release_age(files, [npmrc_setting])).to be_nil
    end

    it "returns nil when the matching file does not set the key" do
      files = [file(".npmrc", "registry=https://example.com\n")]
      expect(described_class.max_configured_release_age(files, [npmrc_setting])).to be_nil
    end

    it "parses a bare integer value" do
      files = [file(".npmrc", "min-release-age=30\n")]
      expect(described_class.max_configured_release_age(files, [npmrc_setting])).to eq(30)
    end

    it "returns Float::INFINITY for a present-but-non-numeric value" do
      files = [file(".npmrc", "min-release-age=7d\n")]
      expect(described_class.max_configured_release_age(files, [npmrc_setting])).to eq(Float::INFINITY)
    end

    it "returns the largest value across multiple matching files" do
      files = [
        file("pnpm-workspace.yaml", "minimumReleaseAge: 60\n"),
        file(".npmrc", "minimum-release-age=120\n")
      ]
      expect(described_class.max_configured_release_age(files, pnpm_settings)).to eq(120)
    end

    it "matches the key/separator per setting (YAML colon vs npmrc equals)" do
      files = [file("pnpm-workspace.yaml", "minimumReleaseAge: 45\n")]
      expect(described_class.max_configured_release_age(files, pnpm_settings)).to eq(45)
    end

    it "uses the last occurrence within a file (npmrc/INI last-key-wins)" do
      files = [file(".npmrc", "min-release-age=30\nmin-release-age=3\n")]
      expect(described_class.max_configured_release_age(files, [npmrc_setting])).to eq(3)
    end

    it "resolves the effective value from the last occurrence, even when non-numeric" do
      files = [file(".npmrc", "min-release-age=30\nmin-release-age=soon\n")]
      expect(described_class.max_configured_release_age(files, [npmrc_setting])).to eq(Float::INFINITY)
    end

    it "parses a YAML value with a trailing inline comment" do
      files = [file("pnpm-workspace.yaml", "minimumReleaseAge: 4320 # 3 days\n")]
      expect(described_class.max_configured_release_age(files, pnpm_settings)).to eq(4320)
    end

    it "parses an npmrc value with a trailing inline comment" do
      files = [file(".npmrc", "min-release-age=30 # about a month\n")]
      expect(described_class.max_configured_release_age(files, [npmrc_setting])).to eq(30)
    end

    it "parses an optionally quoted YAML key and value" do
      files = [file("pnpm-workspace.yaml", "\"minimumReleaseAge\": \"20160\"\n")]
      expect(described_class.max_configured_release_age(files, pnpm_settings)).to eq(20_160)
    end

    [
      ["{ minimumReleaseAge: 10080 }", 10_080],
      ["{ minimumReleaseAge: 0 }", 0],
      ["minimumReleaseAge: >-\n  1440\n", 1440],
      ["window: &window 4320\nminimumReleaseAge: *window\n", 4320],
      ["other:\n  minimumReleaseAge: 10080\n", nil],
      ["minimumReleaseAge: null\n", Float::INFINITY],
      ["minimumReleaseAge: false\n", Float::INFINITY]
    ].each do |content, expected|
      it "reads the top-level YAML setting from #{content.inspect}" do
        files = [file("pnpm-workspace.yaml", content)]

        expect(described_class.max_configured_release_age(files, pnpm_settings)).to eq(expected)
      end
    end

    it "surfaces malformed workspace YAML" do
      files = [file("pnpm-workspace.yaml", "{ minimumReleaseAge: [")]

      expect { described_class.max_configured_release_age(files, pnpm_settings) }.to raise_error(Psych::SyntaxError)
    end

    it "also reads Yarn's native gate from a flow-style YAML mapping" do
      setting = described_class::ReleaseAgeGateSetting.new(
        filename: ".yarnrc.yml", key: "npmMinimalAgeGate", separator: ":"
      )
      files = [file(".yarnrc.yml", "{ npmMinimalAgeGate: 4320 }")]

      expect(described_class.max_configured_release_age(files, [setting])).to eq(4320)
    end

    it "parses an npmrc value with a trailing semicolon comment" do
      files = [file(".npmrc", "min-release-age=3 ; temporary\n")]
      expect(described_class.max_configured_release_age(files, [npmrc_setting])).to eq(3)
    end
  end

  describe "::pnpm_project?" do
    [
      [{ "engines" => { "pnpm" => ">=10" } }, nil, true],
      [{ "engines" => { "pnpm" => ">=10" } }, "package-lock.json", false],
      [{ "packageManager" => "npm@12.2.0", "engines" => { "pnpm" => ">=10" } }, nil, false],
      [{ "packageManager" => "npm@12.2.0" }, "pnpm-lock.yaml", true],
      [{ "packageManager" => "pnpm@12.10.1" }, "yarn.lock", false],
      [{ "engines" => { "npm" => ">=12", "pnpm" => ">=10" } }, nil, false],
      [{}, nil, false]
    ].each do |manifest, lockfile, expected|
      it "uses detector precedence for #{manifest.inspect} and #{lockfile.inspect}" do
        files = [Dependabot::DependencyFile.new(name: "package.json", content: manifest.to_json)]
        files << Dependabot::DependencyFile.new(name: lockfile, content: "") if lockfile

        expect(described_class.pnpm_project?(files)).to be(expected)
      end
    end
  end

  describe "::pnpm_release_age_policies" do
    let(:pnpm_manifest) do
      Dependabot::DependencyFile.new(name: "package.json", content: '{"packageManager":"pnpm@12.10.1"}')
    end

    [
      ["@org/*", "@org/pkg", "1.7.0", true],
      ["@org/pkg@1.7.0", "@org/pkg", "1.7.0", true],
      ["@org/pkg@1.7.0", "@org/pkg", "1.6.0", false],
      ["pkg@1.7.0-beta.1", "pkg", "1.7.0-beta.1", true],
      ["pkg@1.7.0-beta.1", "pkg", "1.7.0", false],
      ["pkg@1.6.0 || 1.7.0", "pkg", "1.7.0", true],
      ["pkg", "other-pkg", "1.7.0", false],
      ["my.pkg", "my-pkg", "1.7.0", false]
    ].each do |selector, name, version, expected|
      it "matches #{selector} against #{name}@#{version}" do
        files = [pnpm_manifest, Dependabot::DependencyFile.new(
          name: "../pnpm-workspace.yaml",
          content: { "minimumReleaseAge" => 1440, "minimumReleaseAgeExclude" => [selector] }.to_yaml
        )]
        policy = described_class.pnpm_release_age_policies(files).first

        expect(policy.excluded?(name, version: Dependabot::NpmAndYarn::Version.new(version))).to be(expected)
      end
    end

    it "rejects malformed native exemption configuration" do
      files = [pnpm_manifest, Dependabot::DependencyFile.new(
        name: "pnpm-workspace.yaml", content: "minimumReleaseAge: 1440\nminimumReleaseAgeExclude: etag\n"
      )]

      expect { described_class.pnpm_release_age_policies(files) }
        .to raise_error(Dependabot::MisconfiguredTooling, /minimumReleaseAgeExclude must be an array/)
    end

    it "rejects a non-mapping workspace configuration" do
      files = [
        pnpm_manifest,
        Dependabot::DependencyFile.new(name: "pnpm-workspace.yaml", content: "- minimumReleaseAge\n")
      ]

      expect { described_class.pnpm_release_age_policies(files) }
        .to raise_error(Dependabot::DependencyFileNotParseable, /Expected a YAML mapping/)
    end
  end

  describe "::npm_supports_min_release_age?" do
    it "is true for npm 11.10.0 and newer" do
      allow(described_class).to receive(:npm_version).and_return(Dependabot::NpmAndYarn::Version.new("11.16.0"))
      expect(described_class.npm_supports_min_release_age?).to be(true)
    end

    it "is true for npm 12" do
      allow(described_class).to receive(:npm_version).and_return(Dependabot::NpmAndYarn::Version.new("12.2.0"))
      expect(described_class.npm_supports_min_release_age?).to be(true)
    end

    it "is false for npm older than 11.10.0" do
      allow(described_class).to receive(:npm_version).and_return(Dependabot::NpmAndYarn::Version.new("11.9.0"))
      expect(described_class.npm_supports_min_release_age?).to be(false)
    end

    it "is false when the npm version cannot be determined" do
      allow(described_class).to receive(:npm_version).and_return(nil)
      expect(described_class.npm_supports_min_release_age?).to be(false)
    end
  end

  describe "Node runtime integration" do
    include NodeRuntimeSpecHelper

    let(:files) { project_dependency_files("npm/node22_dev_engines") }

    before { stub_node_runtime(22) }

    it "installs a project requiring Node 22 even when the default runtime is incompatible" do
      default_node = Dependabot::SharedHelpers.run_shell_command("node -v").strip
      described_class.dependency_files = files
      described_class.npm_version_selector = nil

      Dependabot::SharedHelpers.in_a_temporary_directory do
        File.write("package.json", files.find { |file| file.name == "package.json" }.content)
        command = "install --package-lock-only --ignore-scripts --offline"

        expect { Dependabot::SharedHelpers.run_shell_command("npm #{command}") }
          .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, /EBADDEVENGINES/)

        described_class.run_npm_command(command)

        expect(described_class.node_version).to start_with("22.")
        expect(JSON.parse(File.read("package-lock.json"))["packages"][""]["name"]).to eq("node22-dev-engines")
        expect(Dependabot::SharedHelpers.run_shell_command("node -v").strip).to eq(default_node)
        expect(JSON.parse(File.read("package.json"))["devEngines"]["runtime"])
          .to eq("name" => "node", "version" => "22.x", "onFail" => "error")
      end
    end

    it "selects Node 22 for a warning-only runtime in a real npm command" do
      manifest = Dependabot::DependencyFile.new(
        name: "package.json",
        content: '{"name":"warn-runtime","devEngines":{"runtime":{"name":"node","version":"22.x","onFail":"warn"}}}'
      )
      described_class.dependency_files = [manifest]
      described_class.npm_version_selector = nil

      Dependabot::SharedHelpers.in_a_temporary_directory do
        File.write("package.json", manifest.content)
        described_class.run_npm_command("install --package-lock-only --ignore-scripts --offline")

        expect(described_class.node_version).to start_with("22.")
        expect(JSON.parse(File.read("package-lock.json"))["packages"][""]["name"]).to eq("warn-runtime")
      end
    end

    %w(.nvmrc .node-version).each do |name|
      it "selects Node 22 from #{name} for a real npm command" do
        default_node = Dependabot::SharedHelpers.run_shell_command("node -v").strip
        manifest = Dependabot::DependencyFile.new(name: "package.json", content: '{"name":"version-file-test"}')
        version_file = Dependabot::DependencyFile.new(name: name, content: "22\n", support_file: true)
        described_class.dependency_files = [manifest, version_file]
        described_class.npm_version_selector = nil

        Dependabot::SharedHelpers.in_a_temporary_directory do
          File.write("package.json", manifest.content)
          described_class.run_npm_command("install --package-lock-only --ignore-scripts --offline")

          expect(described_class.node_version).to start_with("22.")
          expect(JSON.parse(File.read("package-lock.json"))["packages"][""]["name"]).to eq("version-file-test")
          expect(Dependabot::SharedHelpers.run_shell_command("node -v").strip).to eq(default_node)
        end
      end
    end
  end

  describe "Corepack with a selected Node runtime" do
    include NodeRuntimeSpecHelper

    it "downloads an uncached pinned pnpm through the proxy and runs it with Node 18" do
      previous_files = described_class.dependency_files
      previous_selector = described_class.npm_version_selector
      registry = CorepackRegistry.new(proxy_only: true)
      manifest = Dependabot::DependencyFile.new(
        name: "package.json",
        content: '{"engines":{"node":"18.x"},"packageManager":"pnpm@10.0.0"}'
      )
      stub_node_runtime(18)
      described_class.dependency_files = [manifest]
      described_class.npm_version_selector = nil

      Dependabot::SharedHelpers.in_a_temporary_directory do
        File.write("package.json", manifest.content)
        env = {
          "COREPACK_HOME" => File.join(Dir.pwd, "empty-corepack-cache"),
          "COREPACK_NPM_REGISTRY" => registry.url,
          "COREPACK_INTEGRITY_KEYS" => registry.integrity_keys,
          "COREPACK_DEFAULT_TO_LATEST" => "0",
          "COREPACK_ENABLE_AUTO_PIN" => "0",
          "COREPACK_ENABLE_DOWNLOAD_PROMPT" => "0",
          "COREPACK_ENABLE_NETWORK" => "1",
          "COREPACK_ENABLE_PROJECT_SPEC" => "1",
          "COREPACK_ENABLE_STRICT" => "1",
          "COREPACK_ENV_FILE" => "0",
          "NODE_USE_ENV_PROXY" => "1",
          "HTTP_PROXY" => registry.proxy_url,
          "HTTPS_PROXY" => registry.proxy_url,
          "http_proxy" => registry.proxy_url,
          "https_proxy" => registry.proxy_url,
          "NO_PROXY" => "",
          "no_proxy" => ""
        }

        expect(described_class.run_pnpm_command("--node-version", env: env).strip).to start_with("v18.")
        expect(registry.proxy.requests).to include("corepack-registry.invalid:80")
        expect(registry.requests).to include("/pnpm/10.0.0", "/pnpm", "/pnpm/-/pnpm-10.0.0.tgz")
        expect(described_class.package_manager_run_command("pnpm@10.1.0", "--node-version", env: env))
          .to start_with("v18.")
        expect(registry.requests).to include("/pnpm/10.1.0", "/pnpm/-/pnpm-10.1.0.tgz")
      end
    ensure
      registry&.close
      described_class.dependency_files = previous_files
      described_class.npm_version_selector = previous_selector
    end
  end

  # Exercise real Corepack with an isolated cache and locally served packages.
  describe "Corepack integration" do
    let(:signatures) { :root }
    let(:registry) { CorepackRegistry.new(signatures: signatures) }
    let(:manifest) { "{}" }
    let(:env) do
      {
        "COREPACK_HOME" => File.join(Dir.pwd, "corepack-cache"),
        "COREPACK_NPM_REGISTRY" => registry.url,
        "COREPACK_INTEGRITY_KEYS" => registry.integrity_keys,
        "COREPACK_DEFAULT_TO_LATEST" => "0",
        "COREPACK_ENABLE_AUTO_PIN" => "0",
        "COREPACK_ENABLE_DOWNLOAD_PROMPT" => "0",
        "COREPACK_ENABLE_NETWORK" => "1",
        "COREPACK_ENABLE_PROJECT_SPEC" => "1",
        "COREPACK_ENABLE_STRICT" => "1",
        "COREPACK_ENV_FILE" => "0",
        "COREPACK_ON_UNVERIFIED_DOWNLOAD" => "ignore",
        "NO_PROXY" => "127.0.0.1"
      }
    end

    around do |example|
      manifest_content = manifest
      Dependabot::SharedHelpers.in_a_temporary_directory do
        File.write("package.json", manifest_content)
        example.run
      ensure
        registry.close
      end
    end

    before do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_call_original
    end

    it "installs a package using signatures from package-root metadata without retrying" do
      described_class.package_manager_install("pnpm", "10.0.0", env: env)

      expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).once
      expect(registry.requests).to include("/pnpm/10.0.0", "/pnpm", "/pnpm/-/pnpm-10.0.0.tgz")
      expect(described_class.package_manager_run_command("pnpm@10.0.0", "-v", env: env)).to eq("10.0.0")
    end

    context "when neither metadata endpoint has signatures" do
      let(:signatures) { :none }

      it "preserves verification when custom integrity keys are configured" do
        expect do
          described_class.package_manager_install("pnpm", "10.0.0", env: env)
        end.to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, /No compatible signature found/)

        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).once
        expect(registry.requests).to include("/pnpm")
      end

      it "retries without verification when no custom integrity keys are configured" do
        registry_env = env.except("COREPACK_INTEGRITY_KEYS")

        described_class.package_manager_install("pnpm", "10.0.0", env: registry_env)

        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).twice
        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).with(
          "corepack install pnpm@10.0.0 --global --cache-only",
          fingerprint: "corepack install <name>@<version> --global --cache-only",
          env: registry_env.merge("COREPACK_INTEGRITY_KEYS" => "")
        ).once
        expect(registry.requests).to include("/pnpm")
        expect(described_class.package_manager_run_command("pnpm@10.0.0", "-v", env: registry_env)).to eq("10.0.0")
      end
    end

    context "when package-root signatures are invalid" do
      let(:signatures) { :invalid }

      it "rejects the package without disabling verification" do
        expect do
          described_class.package_manager_install("pnpm", "10.0.0", env: env)
        end.to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, /Signature does not match/)

        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).once
        expect(registry.requests).to include("/pnpm")
      end
    end

    context "with a devEngines.packageManager range" do
      let(:manifest) { fixture("projects", "corepack", "dev_engines", "package.json") }

      it "uses the newest matching version without adding a packageManager field" do
        expect(described_class.package_manager_version("pnpm", env: env)).to eq("10.1.0")
        expect(registry.requests).to include("/pnpm/10.1.0")
        expect(registry.requests).not_to include("/pnpm/11.0.0")
        expect(File.read("package.json")).to eq(manifest)
      end

      context "with a compatible top-level packageManager" do
        let(:manifest) { JSON.parse(super()).merge("packageManager" => "pnpm@10.0.0").to_json }

        it "gives the top-level packageManager precedence over the range" do
          expect(described_class.package_manager_version("pnpm", env: env)).to eq("10.0.0")
          expect(registry.requests).to include("/pnpm/10.0.0")
          expect(registry.requests).not_to include("/pnpm/10.1.0")
        end
      end
    end
  end
end
