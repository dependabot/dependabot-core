# typed: false
# frozen_string_literal: true

# Sorbet cannot resolve child-context-only project_name and latest_allowable_version fixtures.

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/npm_and_yarn/update_checker/version_resolver"

RSpec.describe Dependabot::NpmAndYarn::UpdateChecker::VersionResolver do
  let(:resolver) do
    described_class.new(
      dependency: dependency,
      dependency_files: dependency_files,
      credentials: credentials,
      latest_allowable_version: latest_allowable_version,
      latest_version_finder: latest_version_finder,
      repo_contents_path: repo_contents_path,
      dependency_group: group,
      security_updates_only: security_updates_only,
      update_cooldown: update_cooldown
    )
  end
  let(:tmp_path) { Dependabot::Utils::BUMP_TMP_DIR_PATH }
  let(:dependency_files) { project_dependency_files(project_name) }
  let(:credentials) do
    [Dependabot::Credential.new(
      {
        "type" => "git_source",
        "host" => "github.com",
        "username" => "x-access-token",
        "password" => "token"
      }
    )]
  end
  let(:repo_contents_path) { build_tmp_repo(project_name, path: "projects") }
  let(:group) { nil }
  let(:security_updates_only) { false }
  let(:update_cooldown) { nil }
  let(:latest_version_finder) do
    Dependabot::NpmAndYarn::UpdateChecker::PackageLatestVersionFinder.new(
      dependency: dependency,
      dependency_files: dependency_files,
      credentials: credentials,
      ignored_versions: [],
      security_advisories: [],
      security_updates_only: security_updates_only,
      cooldown_options: update_cooldown
    )
  end
  let(:react_dom_registry_listing_url) do
    "https://registry.npmjs.org/react-dom"
  end
  let(:react_dom_registry_response) do
    fixture("npm_responses", "react-dom.json")
  end
  let(:react_registry_listing_url) { "https://registry.npmjs.org/react" }
  let(:react_registry_response) do
    fixture("npm_responses", "react.json")
  end
  let(:opentelemetry_api_registry_listing_url) { "https://registry.npmjs.org/%40opentelemetry%2Fapi" }
  let(:opentelemetry_api_registry_response) do
    fixture("npm_responses", "opentelemetry-api.json")
  end
  let(:opentelemetry_context_async_hooks_registry_listing_url) do
    "https://registry.npmjs.org/%40opentelemetry%2Fcontext-async-hooks"
  end
  let(:opentelemetry_context_async_hooks_registry_response) do
    fixture("npm_responses", "opentelemetry-context-async-hooks.json")
  end

  before do
    stub_request(:get, react_dom_registry_listing_url)
      .to_return(status: 200, body: react_dom_registry_response)
    stub_request(:get, react_dom_registry_listing_url + "/latest")
      .to_return(status: 200, body: "{}")
    stub_request(:get, react_registry_listing_url)
      .to_return(status: 200, body: react_registry_response)
    stub_request(:get, react_registry_listing_url + "/latest")
      .to_return(status: 200, body: "{}")
    stub_request(:get, opentelemetry_api_registry_listing_url)
      .to_return(status: 200, body: opentelemetry_api_registry_response)
    stub_request(:get, opentelemetry_context_async_hooks_registry_listing_url)
      .to_return(status: 200, body: opentelemetry_context_async_hooks_registry_response)
  end

  after do
    Dependabot::Experiments.reset!
  end

  describe "#latest_resolvable_version in a group update" do
    subject(:resolved_version) { resolver.latest_resolvable_version }

    let(:project_name) { "npm8/peer_dependency" }
    let(:latest_allowable_version) { Gem::Version.new("15.6.2") }
    let(:dependency) { group_member("react-dom") }
    let(:update_types) { nil }
    let(:pending_members) { {} }
    let(:group) do
      rules = { "patterns" => ["*"], "update-types" => update_types }.compact
      Dependabot::DependencyGroup.new(name: "group", rules: rules).tap do |dependency_group|
        dependency_group.dependencies.push(group_member("react"), group_member("react-dom"))
        dependency_group.pending_members = pending_members
      end
    end
    let(:react_dom_registry_response) do
      registry_response(
        "15.2.0" => { "react" => "^15.2.0" },
        "15.5.0" => { "react" => "^15.2.0" },
        "15.6.2" => { "react" => "^16.0.0" }
      )
    end
    let(:react_registry_response) { registry_response("15.2.0" => {}, "16.3.1" => {}) }
    let(:npm_conflict) do
      "npm ERR! Could not resolve dependency:\nnpm ERR! peer react@\"^16.0.0\" from react-dom@15.6.2"
    end

    def group_member(name)
      Dependabot::Dependency.new(
        name: name,
        version: "15.2.0",
        package_manager: "npm_and_yarn",
        requirements: [{ file: "package.json", requirement: "^15.2.0", groups: ["dependencies"], source: nil }]
      )
    end

    def registry_response(peers_by_version)
      {
        "versions" => peers_by_version.transform_values { |peers| { "peerDependencies" => peers } },
        "dist-tags" => { "latest" => peers_by_version.keys.last }
      }.to_json
    end

    def project_files_with_lodash
      project_dependency_files(project_name).each do |file|
        next unless file.name == "package.json"

        file.content = file.content.sub('"react": "^15.2.0",', '"react": "^15.2.0", "lodash": "1.3.1",')
      end
    end

    before do
      stub_request(:head, %r{\Ahttps://registry\.npmjs\.org/react}).to_return(status: 200)
      allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_npm_command) do |command, **|
        next "" unless command.include?("@#{latest_allowable_version}")

        raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: npm_conflict, error_context: {})
      end
    end

    it "uses the newest version whose peer requirements are met when the group does not update the peer" do
      expect(resolved_version).to eq(Gem::Version.new("15.5.0"))
    end

    context "when the group will also update the peer" do
      let(:pending_members) { { "react" => [] } }

      it "keeps the newest version" do
        expect(resolved_version).to eq(latest_allowable_version)
      end

      context "when the project also depends on lodash 1.3.1" do
        let(:dependency_files) { project_files_with_lodash }

        context "when the new version needs a newer lodash" do
          let(:react_dom_registry_response) do
            registry_response(
              "15.2.0" => { "react" => "^15.2.0" },
              "15.5.0" => { "react" => "^15.2.0" },
              "15.6.2" => { "react" => "^16.0.0", "lodash" => "^4.0.0" }
            )
          end

          it { is_expected.to eq(Gem::Version.new("15.5.0")) }
        end

        context "when the new version of the peer needs a newer lodash" do
          let(:react_registry_response) { registry_response("15.2.0" => {}, "16.3.1" => { "lodash" => "^4.0.0" }) }

          it { is_expected.to eq(Gem::Version.new("15.5.0")) }

          context "when the group will also update lodash, and its new version needs the new version of react" do
            let(:pending_members) { { "react" => [], "lodash" => [] } }

            before do
              stub_request(:head, %r{\Ahttps://registry\.npmjs\.org/lodash}).to_return(status: 200)
              stub_request(:get, %r{\Ahttps://registry\.npmjs\.org/lodash})
                .to_return(status: 200, body: registry_response("1.3.1" => {}, "4.17.21" => { "react" => "^16.0.0" }))
            end

            it "stops at the cycle and does not rely on either of them" do
              expect(resolved_version).to eq(Gem::Version.new("15.5.0"))
            end
          end
        end
      end

      context "when the update types of the group do not allow the new version of the peer" do
        let(:update_types) { %w(minor patch) }

        it { is_expected.to eq(Gem::Version.new("15.5.0")) }
      end

      context "when the peer has no locked version and the group limits the update types" do
        let(:update_types) { %w(minor patch) }
        let(:dependency_files) do
          project_dependency_files(project_name).reject { |file| file.name == "package-lock.json" }
        end
        let(:react_dom_registry_response) do
          registry_response(
            "15.2.0" => { "react" => "^15.2.0" },
            "15.5.0" => { "react" => "^15.2.0" },
            "15.6.2" => { "react" => "^15.6.0" }
          )
        end
        let(:react_registry_response) { registry_response("15.2.0" => {}, "15.6.2" => {}) }
        let(:npm_conflict) do
          "npm ERR! Could not resolve dependency:\nnpm ERR! peer react@\"^15.6.0\" from react-dom@15.6.2"
        end

        it { is_expected.to eq(Gem::Version.new("15.5.0")) }
      end

      context "when the new version of the peer is ignored" do
        let(:pending_members) { { "react" => [">= 16.0.0"] } }

        it { is_expected.to eq(Gem::Version.new("15.5.0")) }
      end
    end

    context "when another member requires the updated dependency" do
      let(:dependency) { group_member("react") }
      let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
      let(:npm_conflict) do
        "npm ERR! Could not resolve dependency:\nnpm ERR! peer react@\"^15.2.0\" from react-dom@15.2.0"
      end

      it "keeps the current version when the group does not update that member" do
        expect(resolved_version).to eq(Gem::Version.new("15.2.0"))
      end

      it "does not update that member through a full unlock" do
        expect(resolver.dependency_updates_from_full_unlock).to be_nil
      end

      context "when the group will update that member to a version that accepts the update" do
        let(:pending_members) { { "react-dom" => [] } }

        it { is_expected.to eq(latest_allowable_version) }

        context "when the new version has a peer requirement that stays unmet" do
          let(:dependency_files) { project_files_with_lodash }
          let(:react_registry_response) { registry_response("15.2.0" => {}, "16.3.1" => { "lodash" => "^4.0.0" }) }

          it { is_expected.to eq(Gem::Version.new("15.2.0")) }
        end
      end
    end

    context "with a yarn.lock" do
      let(:project_name) { "yarn/peer_dependency" }

      before do
        # The yarn.lock of this project resolves react from the Yarn registry
        stub_request(:get, %r{\Ahttps://registry\.yarnpkg\.com/react(/|\z)})
          .to_return(status: 200, body: react_registry_response)
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess).and_call_original
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
          .with(hash_including(function: "yarn:checkPeerDependencies")).and_return(nil)
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
          .with(
            hash_including(function: "yarn:checkPeerDependencies", args: array_including(latest_allowable_version))
          )
          .and_raise(
            Dependabot::SharedHelpers::HelperSubprocessFailed.new(
              message: "\" > react-dom@15.6.2\" has incorrect peer dependency \"react@^16.0.0\"",
              error_context: {}
            )
          )
      end

      it { is_expected.to eq(Gem::Version.new("15.5.0")) }

      context "when the group will also update the peer" do
        let(:pending_members) { { "react" => [] } }

        it { is_expected.to eq(latest_allowable_version) }
      end
    end

    context "with a Yarn Berry lockfile" do
      let(:project_name) { "yarn_berry/peer_dependency" }

      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:yarn_berry_args).and_return("")
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_yarn_command) do |command, **|
          next "" unless command.include?("@#{latest_allowable_version}")

          "➤ YN0060: │ react is listed by your project with version 15.2.0, " \
            "which doesn't satisfy what react-dom (p89012) requests (^16.0.0)."
        end
      end

      it { is_expected.to eq(Gem::Version.new("15.5.0")) }

      context "when the group will also update the peer" do
        let(:pending_members) { { "react" => [] } }

        it { is_expected.to eq(latest_allowable_version) }
      end
    end

    context "with a pnpm-lock.yaml" do
      let(:project_name) { "pnpm/peer_dependency" }

      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, **|
          next "" unless command.include?("@#{latest_allowable_version}")

          ".\n└─┬ react-dom 15.6.2\n  └── ✕ unmet peer react@^16.0.0: found 15.2.0\n"
        end
      end

      it { is_expected.to eq(Gem::Version.new("15.5.0")) }

      context "when the group will also update the peer" do
        let(:pending_members) { { "react" => [] } }

        it { is_expected.to eq(latest_allowable_version) }
      end
    end
  end

  describe "#latest_resolvable_version peer metadata boundary" do
    subject(:resolved_version) { resolver.latest_resolvable_version }

    let(:project_name) { "pnpm/peer_dependency" }
    let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "react-dom",
        version: "15.2.0",
        package_manager: "npm_and_yarn",
        requirements: [{ file: "package.json", requirement: "^15.2.0", groups: ["dependencies"], source: nil }]
      )
    end
    let(:peers) { { "react" => "^16.0.0" } }
    let(:current_peers) { { "react" => "^15.0.0" } }
    let(:react_dom_registry_response) do
      {
        "versions" => {
          "15.2.0" => { "peerDependencies" => current_peers },
          "16.3.1" => { "peerDependencies" => peers },
          "17.0.0" => { "deprecated" => "unused", "peerDependencies" => ["unconsumed"] }
        },
        "dist-tags" => { "latest" => "16.3.1" }
      }.to_json
    end

    before do
      allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, **|
        next "" unless command.include?("@16.3.1")

        raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
          message: "react-dom@16.3.1 requires a peer of react@^16.0.0 but none is installed.",
          error_context: {}
        )
      end
    end

    it "rejects an unsatisfied candidate without reading deprecated release metadata" do
      expect(resolved_version).to eq(Gem::Version.new("15.2.0"))
    end

    context "when the injected window trips the verification of existing lockfile entries" do
      let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 3) }

      before do
        violation = "ERR_PNPM_MINIMUM_RELEASE_AGE_VIOLATION  The lockfile entries failed verification"
        peer_error = "react-dom@16.3.1 requires a peer of react@^16.0.0 but none is installed."
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:pnpm_version)
          .and_return(Dependabot::NpmAndYarn::Version.new("11.0.0"))
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, **|
          if command.include?("--config.minimum-release-age=")
            raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: violation, error_context: {})
          end
          next "" unless command.include?("@16.3.1")

          raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: peer_error, error_context: {})
        end
      end

      it "still reports the peer conflict by retrying without the age override" do
        expect(resolved_version).to eq(Gem::Version.new("15.2.0"))
      end
    end

    context "when resolving a security update under a native window" do
      let(:security_updates_only) { true }
      let(:dependency_files) do
        super() + [Dependabot::DependencyFile.new(name: "pnpm-workspace.yaml", content: "minimumReleaseAge: 10080\n")]
      end

      before do
        window_error = "ERR_PNPM_NO_MATURE_MATCHING_VERSION  Version 16.3.1 (released 1 day ago) of react does not " \
                       "meet the minimumReleaseAge constraint"
        peer_error = "react-dom@16.3.1 requires a peer of react@^16.0.0 but none is installed."
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:pnpm_version)
          .and_return(Dependabot::NpmAndYarn::Version.new("12.10.1"))
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, **|
          unless command.include?("--config.minimum-release-age=0")
            raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: window_error, error_context: {})
          end
          next "" unless command.include?("@16.3.1")

          raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: peer_error, error_context: {})
        end
      end

      it "bypasses the native window so the peer conflict is still found" do
        expect(resolved_version).to eq(Gem::Version.new("15.2.0"))
      end
    end

    context "when the dependency has no locked version" do
      let(:commands) { [] }
      let(:update_cooldown) do
        Dependabot::Package::ReleaseCooldownOptions.new(default_days: 1, semver_major_days: 14)
      end
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "react-dom",
          version: nil,
          package_manager: "npm_and_yarn",
          requirements: [{ file: "package.json", requirement: "^15.2.0", groups: ["dependencies"], source: nil }]
        )
      end

      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:pnpm_version)
          .and_return(Dependabot::NpmAndYarn::Version.new("12.10.1"))
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, **|
          commands << command
          ""
        end
      end

      it "uses the window selection used, which has no current version to compare" do
        resolved_version

        expect(commands).to include(a_string_matching(/@16\.3\.1 --lockfile-only .*minimum-release-age=1440/))
        expect(commands).not_to include(a_string_matching(/minimum-release-age=20160/))
      end
    end

    context "when peer-compatible fallbacks are inside the native cooldown" do
      let(:workspace_content) { "minimumReleaseAge: 10080\n" }
      let(:dependency_files) do
        super() + [Dependabot::DependencyFile.new(name: "pnpm-workspace.yaml", content: workspace_content)]
      end
      let(:react_dom_registry_response) do
        response = JSON.parse(super())
        response["versions"].merge!(
          "15.6.2" => { "peerDependencies" => current_peers },
          "16.2.0" => { "peerDependencies" => current_peers },
          "16.4.0" => { "peerDependencies" => current_peers }
        )
        response["time"] = {
          "15.2.0" => (Time.now.utc - (100 * 24 * 60 * 60)).iso8601,
          "15.6.2" => (Time.now.utc - (10 * 24 * 60 * 60)).iso8601,
          "16.2.0" => (Time.now.utc - (24 * 60 * 60)).iso8601,
          "16.3.1" => (Time.now.utc - (10 * 24 * 60 * 60)).iso8601,
          "16.4.0" => (Time.now.utc - (24 * 60 * 60)).iso8601
        }
        response.to_json
      end

      it "uses the mature peer-compatible fallback" do
        expect(resolved_version.to_s).to eq("15.6.2")
      end

      context "when pnpm exempts a young fallback below the selected target" do
        let(:workspace_content) { "minimumReleaseAge: 10080\nminimumReleaseAgeExclude: ['react-dom@16.2.0']\n" }

        it "allows the native exemption" do
          expect(resolved_version.to_s).to eq("16.2.0")
        end

        context "when Dependabot also has a cooldown" do
          let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 2) }

          it "retains the independent Dependabot window" do
            expect(resolved_version.to_s).to eq("15.6.2")
          end
        end
      end

      context "when pnpm exempts a release above the selected target" do
        let(:workspace_content) { "minimumReleaseAge: 10080\nminimumReleaseAgeExclude: ['react-dom@16.4.0']\n" }

        it "does not exceed the latest allowable version" do
          expect(resolved_version.to_s).to eq("15.6.2")
        end
      end

      context "when resolving a security update" do
        let(:security_updates_only) { true }

        it "bypasses the native window without exceeding the target" do
          expect(resolved_version.to_s).to eq("16.2.0")
        end
      end
    end

    [nil, false, {}].each do |value|
      context "with peer requirements set to #{value.inspect}" do
        let(:peers) { value }

        it "retains the no-peer-requirements behavior" do
          expect(resolved_version).to eq(latest_allowable_version)
        end
      end
    end

    context "with malformed peer metadata on the current version" do
      let(:current_peers) { ["unconsumed"] }

      it "retains the current-version shortcut" do
        expect(resolved_version).to eq(Gem::Version.new("15.2.0"))
      end
    end

    context "with a malformed candidate peer map" do
      let(:peers) { ["invalid"] }

      it "raises a contextual type error instead of a helper fallback" do
        expect { resolved_version }.to raise_error(TypeError, /react-dom.*16\.3\.1.*peerDependencies/)
      end
    end

    context "with a malformed later peer requirement" do
      let(:peers) { { "react" => "<0", "other" => 1 } }

      it "decodes the complete map before checking compatibility" do
        expect { resolved_version }.to raise_error(TypeError, /peerDependencies values must be strings/)
      end
    end

    context "with invalid requirement syntax" do
      let(:peers) { { "react" => "not a requirement" } }

      it "rejects the candidate through the existing syntax handling" do
        expect(resolved_version).to eq(Gem::Version.new("15.2.0"))
      end
    end

    context "when the checker succeeds" do
      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_return("ordinary successful output")
      end

      it "caches a completed empty result" do
        2.times { expect(resolver.latest_resolvable_version).to eq(latest_allowable_version) }
        expect(Dependabot::NpmAndYarn::Helpers).to have_received(:run_pnpm_command).once
      end
    end

    context "when pnpm's follow-up check returns successful stdout" do
      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, **|
          if command == "--filter . peers check"
            "✕ unmet peer react\n    ^16.0.0:\n      react-dom@16.3.1\n"
          else
            'Run "pnpm peers check" to list them.'
          end
        end
      end

      it "does not start interpreting successful output as a failure" do
        expect(resolved_version).to eq(latest_allowable_version)
        expect(Dependabot::NpmAndYarn::Helpers).to have_received(:run_pnpm_command)
          .with("--filter . peers check", fingerprint: "--filter . peers check").once
      end
    end

    context "with an unrecognized helper failure" do
      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: "unrecognized failure", error_context: {})
        )
      end

      it "preserves the fallback to the latest version" do
        expect(resolved_version).to eq(latest_allowable_version)
      end
    end

    context "with an unrelated execution error" do
      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(TypeError, "unrelated error")
      end

      it "does not disguise the error as an empty conflict list" do
        expect { resolved_version }.to raise_error(TypeError, "unrelated error")
      end
    end

    context "with a pre-existing conflict for the same names and a different range" do
      let(:peers) { ["unconsumed"] }

      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, **|
          range = command.include?("@16.3.1") ? "^16.0.0" : "^14.0.0"
          raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
            message: "react-dom@16.3.1 requires a peer of react@#{range} but none is installed.",
            error_context: {}
          )
        end
      end

      it "removes the pre-existing conflict by name pair" do
        expect(resolved_version).to eq(latest_allowable_version)
      end
    end

    context "when the updated dependency is required by a peer" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "react",
          version: "15.2.0",
          package_manager: "npm_and_yarn",
          requirements: [{ file: "package.json", requirement: "^15.2.0", groups: ["dependencies"], source: nil }]
        )
      end
      let(:current_peers) { ["unconsumed"] }

      it "preserves full-unlock payloads and skips non-newer peer candidates before decoding" do
        updates = resolver.dependency_updates_from_full_unlock

        expect(updates.first[:dependency]).to be(dependency)
        expect(updates.map(&:keys)).to eq([%i(dependency version previous_version)] * 2)
        expect(updates.map { |update| [update[:dependency].name, update[:version].to_s, update[:previous_version]] })
          .to eq([["react", "16.3.1", "15.2.0"], ["react-dom", "16.3.1", "15.2.0"]])
      end

      context "when the required peer companion is too young" do
        let(:dependency_files) do
          super() + [Dependabot::DependencyFile.new(name: "pnpm-workspace.yaml", content: "minimumReleaseAge: 10080\n")]
        end
        let(:react_dom_registry_response) do
          response = JSON.parse(super())
          response["time"] = {
            "15.2.0" => (Time.now.utc - (10 * 24 * 60 * 60)).iso8601,
            "16.3.1" => (Time.now.utc - (24 * 60 * 60)).iso8601
          }
          response.to_json
        end

        it "does not unlock a companion within the native window" do
          expect(resolver.dependency_updates_from_full_unlock).to be_nil
        end

        context "when resolving a security update" do
          let(:security_updates_only) { true }

          it "still unlocks the young companion" do
            expect(resolver.dependency_updates_from_full_unlock.map { |update| update[:dependency].name })
              .to eq(%w(react react-dom))
          end
        end
      end
    end
  end

  describe "#latest_resolvable_version" do
    subject(:latest_resolvable_version) { resolver.latest_resolvable_version }

    context "with a yarn-berry project that sets an ENV variable in .yarnrc.yml" do
      let(:project_name) { "yarn_berry/env_variable" }
      let(:latest_allowable_version) { Gem::Version.new("1.3.0") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "left-pad",
          version: "1.0.1",
          requirements: [{
            file: "package.json",
            requirement: "^1.0.1",
            groups: ["dependencies"],
            source: { type: "registry", url: "https://registry.npmjs.org" }
          }],
          package_manager: "npm_and_yarn"
        )
      end

      it { is_expected.to eq(latest_allowable_version) }
    end

    context "with a misconfigured yarn-berry project" do
      let(:project_name) { "yarn_berry/misconfigured" }
      let(:latest_allowable_version) { Gem::Version.new("1.3.0") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "left-pad",
          version: "1.0.1",
          requirements: [{
            file: "package.json",
            requirement: "^1.0.1",
            groups: ["dependencies"],
            source: { type: "registry", url: "https://registry.npmjs.org" }
          }],
          package_manager: "npm_and_yarn"
        )
      end

      it "raises a Dependabot::MisconfiguredTooling error" do
        expect { latest_resolvable_version }.to raise_error(Dependabot::MisconfiguredTooling)
      end
    end

    context "with a misconfigured yarn-berry .yarnrc.yml" do
      let(:project_name) { "yarn_berry/yarnrc_yml_misconfigured" }
      let(:latest_allowable_version) { Gem::Version.new("1.3.0") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "left-pad",
          version: "1.0.1",
          requirements: [{
            file: "package.json",
            requirement: "^1.0.1",
            groups: ["dependencies"],
            source: { type: "registry", url: "https://registry.npmjs.org" }
          }],
          package_manager: "npm_and_yarn"
        )
      end

      it "raises a Dependabot::MisconfiguredTooling error due to invalid .yarnrc.yml file" do
        expect { latest_resolvable_version }.to raise_error(Dependabot::MisconfiguredTooling)
      end
    end

    context "with an npm 8 package-lock.json using the v3 lockfile format" do
      context "when updating a dependency without peer dependency issues" do
        let(:project_name) { "npm8/package-lock-v3" }
        let(:latest_allowable_version) { Gem::Version.new("1.3.0") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "left-pad",
            version: "1.0.1",
            requirements: [{
              file: "package.json",
              requirement: "^1.0.1",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }],
            package_manager: "npm_and_yarn"
          )
        end

        it { is_expected.to eq(latest_allowable_version) }
      end
    end

    context "when updating a dependency with malformed registry configuration" do
      let(:project_name) { "npm6/peer_dependency" }
      let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "react-dom",
          version: "15.2.0",
          package_manager: "npm_and_yarn",
          requirements: [{
            file: "package.json",
            requirement: "^15.2.0",
            groups: ["dependencies"],
            source: { type: "registry", url: "https://registry.yarnpkg.com}/" }
          }]
        )
      end

      context "when accessing a malformed registry requirements" do
        it "raise a helpful error" do
          expect { latest_resolvable_version }.to raise_error do |error|
            expect(error.message).to include("bad URI (is not URI?)")
          end
        end
      end
    end

    context "with a npm 8 package-lock.json" do
      context "when updating a dependency without peer dependency issues" do
        let(:project_name) { "npm8/package-lock" }
        let(:latest_allowable_version) { Gem::Version.new("1.3.0") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "left-pad",
            version: "1.0.1",
            requirements: [{
              file: "package.json",
              requirement: "^1.0.1",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }],
            package_manager: "npm_and_yarn"
          )
        end

        it { is_expected.to eq(latest_allowable_version) }
      end

      describe "updating a dependency with a peer requirement" do
        let(:project_name) { "npm8/peer_dependency" }
        let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react-dom",
            version: "15.2.0",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^15.2.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        it { is_expected.to eq(Gem::Version.new("16.3.1")) }
      end

      describe "updating a dependency with a peer requirement and some badly written peer dependency requirements" do
        let(:project_name) { "npm8/peer_dependency" }
        let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react-dom",
            version: "15.2.0",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^15.2.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end
        let(:react_dom_registry_response) do
          fixture("npm_responses", "react-dom-bad-reqs.json")
        end

        it { is_expected.to eq(Gem::Version.new("16.3.1")) }
      end

      describe "updating a dependency with a peer requirement that has (old) peer requirements that aren't included" do
        let(:project_name) { "npm8/peer_dependency_changed" }
        let(:latest_allowable_version) { Gem::Version.new("2.2.4") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react-apollo",
            version: "2.1.8",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^2.1.8",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        let(:react_apollo_registry_listing_url) do
          "https://registry.npmjs.org/react-apollo"
        end
        let(:react_apollo_registry_response) do
          fixture("npm_responses", "react-apollo.json")
        end

        before do
          stub_request(:get, react_apollo_registry_listing_url)
            .to_return(status: 200, body: react_apollo_registry_response)
          stub_request(:get, react_apollo_registry_listing_url + "/latest")
            .to_return(status: 200, body: "{}")
        end

        # Upgrading react-apollo is blocked by our apollo-client version.
        # This test also checks that the old peer requirement on redux, which
        # is no longer in the package.json, doesn't cause any problems *and*
        # tests that complicated react peer requirements are processed OK.
        it { is_expected.to eq(Gem::Version.new("2.2.4")) }
      end

      describe "updating a dependency with a peer requirement that previously had the peer dep as a normal dep" do
        let(:project_name) { "npm8/peer_dependency_switch" }
        let(:latest_allowable_version) { Gem::Version.new("2.5.4") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react-burger-menu",
            version: "1.8.4",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "~1.8.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        let(:react_burger_menu_registry_listing_url) do
          "https://registry.npmjs.org/react-burger-menu"
        end
        let(:react_burger_menu_registry_response) do
          fixture("npm_responses", "react-burger-menu.json")
        end

        before do
          stub_request(:get, react_burger_menu_registry_listing_url)
            .to_return(status: 200, body: react_burger_menu_registry_response)
          stub_request(
            :get,
            react_burger_menu_registry_listing_url + "/latest"
          ).to_return(status: 200, body: "{}")
        end

        # NOTE: npm 8 automatically installs the peer requirement react and react-dom :tada:
        it { is_expected.to eq(Gem::Version.new("2.5.4")) }
      end

      describe "updating a dependency that is a peer requirement" do
        let(:project_name) { "npm8/peer_dependency" }
        let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react",
            version: "15.2.0",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^15.2.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        it { is_expected.to eq(Gem::Version.new("16.3.1")) }
      end

      describe "updating a dependency that is a peer requirement with two semver constraints" do
        let(:project_name) { "npm8/peer_dependency_two_semver_constraints" }
        let(:latest_allowable_version) { Gem::Version.new("1.1.0") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "@opentelemetry/api",
            version: "1.0.4",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: ">=1.0.0 <1.1.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        it { is_expected.to eq(Gem::Version.new("1.1.0")) }
      end

      describe "updating a dependency that is a peer requirement of multiple dependencies" do
        let(:project_name) { "npm8/peer_dependency_multiple" }
        let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react",
            version: "0.14.2",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "0.14.2",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        it { is_expected.to eq(Gem::Version.new("16.3.1")) }

        context "with a dependency group containing the peer" do
          let(:group) do
            group = Dependabot::DependencyGroup.new(
              name: "group",
              rules: {}
            )
            group.dependencies.push(dependency)
            group
          end

          it { is_expected.to eq(Gem::Version.new("16.3.1")) }
        end
      end
    end

    context "with a npm 6 package-lock.json" do
      context "when updating a dependency without peer dependency issues" do
        let(:project_name) { "npm6/simple" }
        let(:latest_allowable_version) { Gem::Version.new("1.0.0") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "etag",
            version: "1.0.0",
            requirements: [{
              file: "package.json",
              requirement: "^1.0.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }],
            package_manager: "npm_and_yarn"
          )
        end

        it { is_expected.to eq(latest_allowable_version) }

        context "when requirement is a git dependency" do
          let(:manifest_fixture_name) { "git_dependency.json" }
          let(:npm_lock_fixture_name) { "git_dependency.json" }
          let(:latest_allowable_version) do
            "0c6b15a88bc10cd47f67a09506399dfc9ddc075d"
          end
          let(:dependency) do
            Dependabot::Dependency.new(
              name: "is-number",
              version: "af885e2e890b9ef0875edd2b117305119ee5bdc5",
              requirements: [{
                requirement: nil,
                file: "package.json",
                groups: ["devDependencies"],
                source: {
                  type: "git",
                  url: "https://github.com/jonschlinkert/is-number",
                  branch: nil,
                  ref: "master"
                }
              }],
              package_manager: "npm_and_yarn"
            )
          end

          it { is_expected.to eq(latest_allowable_version) }
        end
      end

      context "when updating a dependency with a peer requirement" do
        let(:project_name) { "npm6/peer_dependency" }
        let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react-dom",
            version: "15.2.0",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^15.2.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        it { is_expected.to eq(Gem::Version.new("15.2.0")) }

        context "when some badly written peer dependency requirements" do
          let(:react_dom_registry_response) do
            fixture("npm_responses", "react-dom-bad-reqs.json")
          end

          it { is_expected.to eq(Gem::Version.new("15.2.0")) }
        end

        context "when it has (old) peer requirements that aren't included" do
          let(:project_name) { "npm6/peer_dependency_changed" }
          let(:latest_allowable_version) { Gem::Version.new("2.2.4") }
          let(:dependency) do
            Dependabot::Dependency.new(
              name: "react-apollo",
              version: "2.1.8",
              package_manager: "npm_and_yarn",
              requirements: [{
                file: "package.json",
                requirement: "^2.1.8",
                groups: ["dependencies"],
                source: { type: "registry", url: "https://registry.npmjs.org" }
              }]
            )
          end

          let(:react_apollo_registry_listing_url) do
            "https://registry.npmjs.org/react-apollo"
          end
          let(:react_apollo_registry_response) do
            fixture("npm_responses", "react-apollo.json")
          end

          before do
            stub_request(:get, react_apollo_registry_listing_url)
              .to_return(status: 200, body: react_apollo_registry_response)
            stub_request(:get, react_apollo_registry_listing_url + "/latest")
              .to_return(status: 200, body: "{}")
          end

          # Upgrading react-apollo is blocked by our apollo-client version.
          # This test also checks that the old peer requirement on redux, which
          # is no longer in the package.json, doesn't cause any problems *and*
          # tests that complicated react peer requirements are processed OK.
          it { is_expected.to eq(Gem::Version.new("2.1.9")) }
        end

        context "when the peer dependency was previously a normal dependency" do
          let(:project_name) { "npm6/peer_dependency_switch" }
          let(:latest_allowable_version) { Gem::Version.new("2.5.4") }
          let(:dependency) do
            Dependabot::Dependency.new(
              name: "react-burger-menu",
              version: "1.8.4",
              package_manager: "npm_and_yarn",
              requirements: [{
                file: "package.json",
                requirement: "~1.8.0",
                groups: ["dependencies"],
                source: { type: "registry", url: "https://registry.npmjs.org" }
              }]
            )
          end

          let(:react_burger_menu_registry_listing_url) do
            "https://registry.npmjs.org/react-burger-menu"
          end
          let(:react_burger_menu_registry_response) do
            fixture("npm_responses", "react-burger-menu.json")
          end

          before do
            stub_request(:get, react_burger_menu_registry_listing_url)
              .to_return(status: 200, body: react_burger_menu_registry_response)
            stub_request(
              :get,
              react_burger_menu_registry_listing_url + "/latest"
            ).to_return(status: 200, body: "{}")
          end

          it { is_expected.to eq(Gem::Version.new("1.9.0")) }
        end
      end

      context "when updating a dependency that is a peer requirement" do
        let(:project_name) { "npm6/peer_dependency" }
        let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react",
            version: "15.2.0",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^15.2.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        it { is_expected.to eq(Gem::Version.new("15.6.2")) }

        context "when dealing with multiple dependencies" do
          let(:project_name) { "npm6/peer_dependency_multiple" }
          let(:dependency) do
            Dependabot::Dependency.new(
              name: "react",
              version: "0.14.2",
              package_manager: "npm_and_yarn",
              requirements: [{
                file: "package.json",
                requirement: "0.14.2",
                groups: ["dependencies"],
                source: { type: "registry", url: "https://registry.npmjs.org" }
              }]
            )
          end

          it { is_expected.to eq(Gem::Version.new("0.14.9")) }
        end
      end
    end

    context "with a npm-shrinkwrap.json" do
      # Shrinkwrap case is mainly covered by package-lock.json specs (since
      # resolution is identical). Single spec ensures things are working
      context "when updating a dependency with a peer requirement" do
        let(:project_name) { "npm6/peer_dependency_shrinkwrap" }
        let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react-dom",
            version: "15.2.0",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^15.2.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        it { is_expected.to eq(Gem::Version.new("16.3.1")) }
      end
    end

    context "with no lockfile" do
      context "when updating a tightly coupled monorepo dependency" do
        let(:project_name) { "npm6/peer_dependency_no_lockfile" }
        let(:latest_allowable_version) { Gem::Version.new("2.5.21") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "vue",
            version: nil,
            requirements: [{
              file: "package.json",
              requirement: "2.5.20",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }],
            package_manager: "npm_and_yarn"
          )
        end

        context "with other parts of the monorepo present" do
          let(:project_name) { "npm6/monorepo_dep_multiple_no_lockfile" }

          it { is_expected.to be_nil }
        end

        context "without other parts of the monorepo" do
          let(:project_name) { "npm6/monorepo_dep_single_no_lockfile" }

          it { is_expected.to eq(latest_allowable_version) }
        end
      end

      context "when updating a dependency without peer dependency issues" do
        let(:project_name) { "npm6/peer_dependency_no_lockfile" }
        let(:latest_allowable_version) { Gem::Version.new("1.0.0") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "etag",
            version: nil,
            requirements: [{
              file: "package.json",
              requirement: "^1.0.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }],
            package_manager: "npm_and_yarn"
          )
        end

        it { is_expected.to eq(latest_allowable_version) }

        context "when requirement is a git dependency" do
          let(:project_name) { "npm6/git_dependency_no_lockfile" }
          let(:latest_allowable_version) do
            "0c6b15a88bc10cd47f67a09506399dfc9ddc075d"
          end
          let(:dependency) do
            Dependabot::Dependency.new(
              name: "is-number",
              version: nil,
              requirements: [{
                requirement: nil,
                file: "package.json",
                groups: ["devDependencies"],
                source: {
                  type: "git",
                  url: "https://github.com/jonschlinkert/is-number",
                  branch: nil,
                  ref: "master"
                }
              }],
              package_manager: "npm_and_yarn"
            )
          end

          it { is_expected.to eq(latest_allowable_version) }
        end
      end

      context "when updating a dependency with a peer requirement" do
        let(:project_name) { "npm6/peer_dependency_no_lockfile" }
        let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react-dom",
            version: nil,
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^15.2.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        # We don't handle updates without a lockfile properly yet
        it { is_expected.to eq(Gem::Version.new("16.3.1")) }

        context "when the version is acceptable" do
          let(:latest_allowable_version) { Gem::Version.new("15.6.2") }

          it { is_expected.to eq(Gem::Version.new("15.6.2")) }
        end

        context "when requirement is a git dependency" do
          let(:project_name) { "npm6/peer_dependency_git_no_lockfile" }
          let(:latest_allowable_version) do
            "1af607cc24ee57b338c18e1a67eae445da86b316"
          end
          let(:dependency) do
            Dependabot::Dependency.new(
              name: "@trainline/react-skeletor",
              version: nil,
              requirements: [{
                requirement: nil,
                file: "package.json",
                groups: ["dependencies"],
                source: {
                  type: "git",
                  url: "https://github.com/trainline/react-skeletor",
                  branch: nil,
                  ref: "master"
                }
              }],
              package_manager: "npm_and_yarn"
            )
          end

          it { is_expected.to eq(latest_allowable_version) }
        end
      end

      context "when updating a dependency that is a peer requirement" do
        let(:project_name) { "npm6/peer_dependency_no_lockfile" }
        let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react",
            version: nil,
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^15.2.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        it { is_expected.to eq(Gem::Version.new("16.3.1")) }
      end

      context "when there are already peer requirement issues" do
        let(:project_name) { "npm6/peer_dependency_mismatch_no_lockfile" }

        context "when dealing with a dependency with issues" do
          let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
          let(:dependency) do
            Dependabot::Dependency.new(
              name: "react",
              version: nil,
              package_manager: "npm_and_yarn",
              requirements: [{
                file: "package.json",
                requirement: "^15.2.0",
                groups: ["dependencies"],
                source: { type: "registry", url: "https://registry.npmjs.org" }
              }]
            )
          end

          it { is_expected.to eq(Gem::Version.new("16.3.1")) }
        end

        context "when updating an unrelated dependency" do
          let(:latest_allowable_version) { Gem::Version.new("0.2.1") }
          let(:dependency) do
            Dependabot::Dependency.new(
              name: "fetch-factory",
              version: nil,
              package_manager: "npm_and_yarn",
              requirements: [{
                file: "package.json",
                requirement: "^0.0.1",
                groups: ["dependencies"],
                source: { type: "registry", url: "https://registry.npmjs.org" }
              }]
            )
          end

          it { is_expected.to eq(Gem::Version.new("0.2.1")) }

          context "with a dependency version that can't be found" do
            let(:project_name) { "npm6/yanked_version_no_lockfile" }
            let(:latest_allowable_version) { Gem::Version.new("99.0.0") }
            let(:dependency) do
              Dependabot::Dependency.new(
                name: "fetch-factory",
                version: nil,
                package_manager: "npm_and_yarn",
                requirements: [{
                  file: "package.json",
                  requirement: "^99.0.0",
                  groups: ["dependencies"],
                  source: { type: "registry", url: "https://registry.npmjs.org" }
                }]
              )
            end

            # We let the latest version through here, rather than raising.
            # Eventually error handling should be moved from the FileUpdater
            # to here
            it { is_expected.to eq(Gem::Version.new("99.0.0")) }
          end
        end
      end
    end

    context "with a yarn berry lockfile" do
      context "when updating a dependency with a peer requirement" do
        let(:project_name) { "yarn_berry/peer_dependency" }
        let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react-dom",
            version: "15.2.0",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^15.2.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        it "keeps the current version when the update requires an incompatible React peer" do
          expect(latest_resolvable_version).to eq(Gem::Version.new("15.2.0"))
        end
      end
    end

    context "with a yarn.lock" do
      context "when updating a dependency without peer dependency issues" do
        let(:project_name) { "yarn/simple" }
        let(:latest_allowable_version) { Gem::Version.new("1.0.0") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "etag",
            version: "1.0.0",
            requirements: [{
              file: "package.json",
              requirement: "^1.0.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }],
            package_manager: "npm_and_yarn"
          )
        end

        it { is_expected.to eq(latest_allowable_version) }

        context "when requirement is a git dependency" do
          let(:project_name) { "yarn/git_dependency" }
          let(:latest_allowable_version) do
            "0c6b15a88bc10cd47f67a09506399dfc9ddc075d"
          end
          let(:dependency) do
            Dependabot::Dependency.new(
              name: "is-number",
              version: "af885e2e890b9ef0875edd2b117305119ee5bdc5",
              requirements: [{
                requirement: nil,
                file: "package.json",
                groups: ["devDependencies"],
                source: {
                  type: "git",
                  url: "https://github.com/jonschlinkert/is-number",
                  branch: nil,
                  ref: "master"
                }
              }],
              package_manager: "npm_and_yarn"
            )
          end

          it { is_expected.to eq(latest_allowable_version) }
        end
      end

      context "when updating a dependency with a peer requirement" do
        let(:project_name) { "yarn/peer_dependency" }
        let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react-dom",
            version: "15.2.0",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^15.2.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        it { is_expected.to eq(Gem::Version.new("15.2.0")) }

        context "when the peer dependency was previously a normal dependency" do
          let(:project_name) { "yarn/peer_dependency_switch" }
          let(:latest_allowable_version) { Gem::Version.new("2.5.4") }
          let(:dependency) do
            Dependabot::Dependency.new(
              name: "react-burger-menu",
              version: "1.8.4",
              package_manager: "npm_and_yarn",
              requirements: [{
                file: "package.json",
                requirement: "~1.8.0",
                groups: ["dependencies"],
                source: { type: "registry", url: "https://registry.npmjs.org" }
              }]
            )
          end

          let(:react_burger_menu_registry_listing_url) do
            "https://registry.npmjs.org/react-burger-menu"
          end
          let(:react_burger_menu_registry_response) do
            fixture("npm_responses", "react-burger-menu.json")
          end

          before do
            stub_request(:get, react_burger_menu_registry_listing_url)
              .to_return(status: 200, body: react_burger_menu_registry_response)
            stub_request(
              :get,
              react_burger_menu_registry_listing_url + "/latest"
            ).to_return(status: 200, body: "{}")
          end

          it { is_expected.to eq(Gem::Version.new("1.9.0")) }
        end
      end

      context "when updating a dependency that is a peer requirement" do
        let(:project_name) { "yarn/peer_dependency" }
        let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react",
            version: "15.2.0",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^15.2.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        it { is_expected.to eq(Gem::Version.new("15.6.2")) }

        context "when dealing with multiple dependencies" do
          let(:project_name) { "yarn/peer_dependency_multiple" }
          let(:dependency) do
            Dependabot::Dependency.new(
              name: "react",
              version: "0.14.2",
              package_manager: "npm_and_yarn",
              requirements: [{
                file: "package.json",
                requirement: "0.14.2",
                groups: ["dependencies"],
                source: { type: "registry", url: "https://registry.npmjs.org" }
              }]
            )
          end

          it { is_expected.to eq(Gem::Version.new("0.14.9")) }
        end
      end
    end

    context "with a pnpm-lock.yaml" do
      context "when updating a dependency without peer dependency issues" do
        let(:project_name) { "pnpm/pnpm-lock" }
        let(:latest_allowable_version) { Gem::Version.new("1.3.0") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "left-pad",
            version: "1.0.1",
            requirements: [{
              file: "package.json",
              requirement: "^1.0.1",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }],
            package_manager: "npm_and_yarn"
          )
        end

        it { is_expected.to eq(latest_allowable_version) }
      end

      context "when updating a catalog dependency" do
        let(:project_name) { "pnpm/catalog_prettier" }
        let(:latest_allowable_version) { Gem::Version.new("3.3.3") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "prettier",
            version: "3.4.2",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "pnpm-workspace.yaml",
              requirement: "^3.3.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        it "leaves the manifest in the working tree untouched" do
          latest_resolvable_version

          manifest = JSON.parse(File.read(File.join(repo_contents_path, "package.json")))
          expect(manifest.dig("devDependencies", "prettier")).to eq("catalog:")
        end
      end

      describe "updating a dependency with a peer requirement" do
        let(:project_name) { "pnpm/peer_dependency" }
        let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react-dom",
            version: "15.2.0",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^15.2.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        it { is_expected.to eq(Gem::Version.new("15.2.0")) }
      end

      describe "updating a dependency with a peer requirement and some badly written peer dependency requirements" do
        let(:project_name) { "pnpm/peer_dependency" }
        let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react-dom",
            version: "15.2.0",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^15.2.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end
        let(:react_dom_registry_response) do
          fixture("npm_responses", "react-dom-bad-reqs.json")
        end

        it { is_expected.to eq(Gem::Version.new("15.2.0")) }
      end

      describe "updating a dependency with a peer requirement that has (old) peer requirements that aren't included" do
        let(:project_name) { "pnpm/peer_dependency_changed" }
        let(:latest_allowable_version) { Gem::Version.new("2.2.4") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react-apollo",
            version: "2.1.8",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^2.1.8",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        let(:react_apollo_registry_listing_url) do
          "https://registry.npmjs.org/react-apollo"
        end
        let(:react_apollo_registry_response) do
          fixture("npm_responses", "react-apollo.json")
        end

        before do
          stub_request(:get, react_apollo_registry_listing_url)
            .to_return(status: 200, body: react_apollo_registry_response)
          stub_request(:get, react_apollo_registry_listing_url + "/latest")
            .to_return(status: 200, body: "{}")
        end

        # Upgrading react-apollo is blocked by our apollo-client version.
        # This test also checks that the old peer requirement on redux, which
        # is no longer in the package.json, doesn't cause any problems *and*
        # tests that complicated react peer requirements are processed OK.
        it { is_expected.to eq(Gem::Version.new("2.1.9")) }
      end

      describe "updating a dependency with a peer requirement that previously had the peer dep as a normal dep" do
        let(:project_name) { "pnpm/peer_dependency_switch" }
        let(:latest_allowable_version) { Gem::Version.new("2.5.4") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react-burger-menu",
            version: "1.8.4",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "~1.8.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        let(:react_burger_menu_registry_listing_url) do
          "https://registry.npmjs.org/react-burger-menu"
        end
        let(:react_burger_menu_registry_response) do
          fixture("npm_responses", "react-burger-menu.json")
        end

        before do
          stub_request(:get, react_burger_menu_registry_listing_url)
            .to_return(status: 200, body: react_burger_menu_registry_response)
          stub_request(
            :get,
            react_burger_menu_registry_listing_url + "/latest"
          ).to_return(status: 200, body: "{}")
        end

        # NOTE: pnpm automatically installs the peer requirement react and react-dom :tada:
        it { is_expected.to eq(Gem::Version.new("2.5.4")) }
      end

      describe "updating a dependency that is a peer requirement" do
        let(:project_name) { "pnpm/peer_dependency" }
        let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react",
            version: "15.2.0",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^15.2.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        it { is_expected.to eq(Gem::Version.new("15.6.2")) }
      end

      describe "updating a dependency that is a peer requirement with two semver constraints" do
        let(:project_name) { "pnpm/peer_dependency_two_semver_constraints" }
        let(:latest_allowable_version) { Gem::Version.new("1.1.0") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "@opentelemetry/api",
            version: "1.0.4",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: ">=1.0.0 <1.1.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        it { is_expected.to eq(Gem::Version.new("1.0.4")) }
      end

      describe "updating a dependency that is a peer requirement of multiple dependencies" do
        let(:project_name) { "pnpm/peer_dependency_multiple" }
        let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react",
            version: "0.14.2",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "0.14.2",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        it { is_expected.to eq(Gem::Version.new("0.14.9")) }

        context "when pnpm reports a conflicting peer" do
          before do
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, **_kwargs|
              if command == "--filter . peers check"
                raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                  message: <<~OUTPUT,
                    Issues with peer dependencies found

                    ✕ conflicting peer react
                      Wanted:
                        ^0.14.0:
                          react-modal@0.6.1
                        "^0.14.9 || ^15.3.0":
                          react-tabs@1.1.0
                  OUTPUT
                  error_context: {}
                )
              end

              command.include?("@16.3.1") ? 'Run "pnpm peers check" to list them.' : ""
            end
          end

          it { is_expected.to eq(Gem::Version.new("0.14.9")) }
        end
      end

      describe "when pnpm returns ERR_PNPM_TRUST_DOWNGRADE" do
        let(:project_name) { "pnpm/pnpm-lock" }
        let(:latest_allowable_version) { Gem::Version.new("1.3.0") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "left-pad",
            version: "1.0.1",
            requirements: [{
              file: "package.json",
              requirement: "^1.0.1",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }],
            package_manager: "npm_and_yarn"
          )
        end
        let(:left_pad_registry_listing_url) { "https://registry.npmjs.org/left-pad" }
        let(:left_pad_registry_response) { fixture("npm_responses", "left-pad.json") }

        before do
          stub_request(:get, left_pad_registry_listing_url)
            .to_return(status: 200, body: left_pad_registry_response)
          stub_request(:get, left_pad_registry_listing_url + "/latest")
            .to_return(status: 200, body: "{}")
        end

        context "when all versions fail trust downgrade" do
          before do
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
              .and_raise(
                Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                  message: "ERR_PNPM_TRUST_DOWNGRADE  High-risk trust downgrade for " \
                           "\"left-pad@1.3.0\" (possible package takeover)",
                  error_context: {}
                )
              )
          end

          it "returns nil when no fallback version passes trust check" do
            expect(resolver.latest_resolvable_version).to be_nil
          end
        end

        context "when an older version passes the trust check" do
          before do
            # Only the latest version (1.3.0) fails trust downgrade;
            # older versions succeed (no error raised).
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, **_kwargs|
              if command.include?("@1.3.0")
                raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                  message: "ERR_PNPM_TRUST_DOWNGRADE  High-risk trust downgrade for " \
                           "\"left-pad@1.3.0\" (possible package takeover)",
                  error_context: {}
                )
              end
              "" # Success for other versions
            end
          end

          it "falls back to the highest version without trust downgrade" do
            result = resolver.latest_resolvable_version
            expect(result).to eq(Gem::Version.new("1.2.0"))
          end

          context "when the highest trusted fallback is too young" do
            let(:dependency_files) do
              super() +
                [Dependabot::DependencyFile.new(name: "pnpm-workspace.yaml", content: "minimumReleaseAge: 10080\n")]
            end
            let(:left_pad_registry_response) do
              response = JSON.parse(super())
              response["time"]["1.2.0"] = (Time.now.utc - (24 * 60 * 60)).iso8601
              response.to_json
            end

            it "skips the young trusted release" do
              expect(resolver.latest_resolvable_version.to_s).to eq("1.1.3")
            end

            context "when resolving a security update" do
              let(:security_updates_only) { true }

              it "allows the young trusted release" do
                expect(resolver.latest_resolvable_version.to_s).to eq("1.2.0")
              end
            end
          end
        end

        context "when multiple older versions also fail trust downgrade" do
          before do
            # 1.3.0 and 1.2.0 fail trust downgrade; 1.1.3 succeeds
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, **_kwargs|
              if command.include?("@1.3.0") || command.include?("@1.2.0")
                raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                  message: "ERR_PNPM_TRUST_DOWNGRADE  High-risk trust downgrade for " \
                           "\"left-pad\" (possible package takeover)",
                  error_context: {}
                )
              end
              "" # Success for other versions
            end
          end

          it "skips failing versions and falls back to the first passing one" do
            result = resolver.latest_resolvable_version
            expect(result).to eq(Gem::Version.new("1.1.3"))
          end
        end

        context "when fallback limit is exceeded" do
          before do
            # Stub the constant to 2 so we only check 2 candidates (1.2.0, 1.1.3)
            stub_const(
              "Dependabot::NpmAndYarn::UpdateChecker::VersionResolver::MAX_TRUST_DOWNGRADE_FALLBACK_ATTEMPTS", 2
            )

            # 1.2.0 and 1.1.3 are checked (within limit) but both fail;
            # versions below are truncated by the limit.
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, **_kwargs|
              if command.include?("@1.3.0") || command.include?("@1.2.0") || command.include?("@1.1.3")
                raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                  message: "ERR_PNPM_TRUST_DOWNGRADE  High-risk trust downgrade for " \
                           "\"left-pad\" (possible package takeover)",
                  error_context: {}
                )
              end
              "" # Would pass, but not reached due to the limit
            end
          end

          it "returns nil after checking only the limited number of versions" do
            expect(resolver.latest_resolvable_version).to be_nil
            expect(Dependabot::NpmAndYarn::Helpers).to have_received(:run_pnpm_command).exactly(3).times
          end
        end

        context "when a fallback probe raises an unrelated error" do
          let(:commands) { [] }

          before do
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, **|
              commands << command
              if command.include?("@1.3.0")
                raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                  message: "ERR_PNPM_TRUST_DOWNGRADE left-pad@1.3.0",
                  error_context: {}
                )
              end
              if command.include?("@1.2.0") && commands.one? { |entry| entry.include?("@1.2.0") }
                raise TypeError, "unrelated probe failure"
              end

              ""
            end
          end

          it "restores the original trust state and cached peer check before retrying" do
            expect { resolver.latest_resolvable_version }.to raise_error(TypeError, "unrelated probe failure")

            expect(resolver.latest_resolvable_version).to eq(Gem::Version.new("1.2.0"))
            expect(commands.count { |command| command.include?("@1.3.0") }).to eq(1)
            expect(commands.count { |command| command.include?("@1.2.0") }).to eq(2)
          end
        end

        context "when the only passing version equals the current version" do
          let(:dependency) do
            Dependabot::Dependency.new(
              name: "left-pad",
              version: "1.2.0",
              requirements: [{
                file: "package.json",
                requirement: "^1.0.1",
                groups: ["dependencies"],
                source: { type: "registry", url: "https://registry.npmjs.org" }
              }],
              package_manager: "npm_and_yarn"
            )
          end

          before do
            # All versions above 1.2.0 (only 1.3.0 in this fixture) fail trust downgrade,
            # and candidates below current version are filtered out.
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, **_kwargs|
              if command.include?("@1.3.0")
                raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                  message: "ERR_PNPM_TRUST_DOWNGRADE  High-risk trust downgrade for " \
                           "\"left-pad@1.3.0\" (possible package takeover)",
                  error_context: {}
                )
              end
              ""
            end
          end

          it "returns nil to avoid a no-op update" do
            expect(resolver.latest_resolvable_version).to be_nil
          end
        end
      end

      describe "when pnpm's release-age window blocks a version" do
        let(:project_name) { "pnpm/pnpm-lock" }
        let(:latest_allowable_version) { Gem::Version.new("1.3.0") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "left-pad",
            version: "1.0.1",
            requirements: [{
              file: "package.json",
              requirement: "^1.0.1",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }],
            package_manager: "npm_and_yarn"
          )
        end
        let(:left_pad_registry_listing_url) { "https://registry.npmjs.org/left-pad" }
        let(:left_pad_registry_response) { fixture("npm_responses", "left-pad.json") }
        let(:blocked_versions) { ["@1.3.0"] }
        let(:commands) { [] }

        before do
          stub_request(:get, left_pad_registry_listing_url)
            .to_return(status: 200, body: left_pad_registry_response)
          stub_request(:get, left_pad_registry_listing_url + "/latest")
            .to_return(status: 200, body: "{}")
          release_age_message = fixture("pnpm_errors", "pnpm12", "no_mature_matching_version.txt")
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, **|
            commands << command
            if blocked_versions.any? { |version| command.include?(version) }
              raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                message: release_age_message,
                error_context: {}
              )
            end
            ""
          end
        end

        it "falls back to the next eligible version" do
          expect(resolver.latest_resolvable_version.to_s).to eq("1.2.0")
        end

        context "when several versions are blocked" do
          let(:blocked_versions) { ["@1.3.0", "@1.2.0"] }

          it "skips them to the first version pnpm accepts" do
            expect(resolver.latest_resolvable_version.to_s).to eq("1.1.3")
          end
        end

        context "when every candidate is blocked" do
          let(:blocked_versions) { ["@1."] }

          it "returns nil so the update is reported as not possible" do
            expect(resolver.latest_resolvable_version).to be_nil
          end
        end

        context "when the fallback limit is exceeded" do
          let(:blocked_versions) { ["@1.3.0", "@1.2.0", "@1.1.3"] }

          before do
            stub_const(
              "Dependabot::NpmAndYarn::UpdateChecker::VersionResolver::MAX_TRUST_DOWNGRADE_FALLBACK_ATTEMPTS", 2
            )
          end

          it "stops after the limited number of candidates" do
            expect(resolver.latest_resolvable_version).to be_nil
            expect(commands.size).to eq(3)
          end
        end

        context "when the highest fallback is inside the Dependabot cooldown" do
          let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7) }
          let(:left_pad_registry_response) do
            response = JSON.parse(super())
            response["time"]["1.2.0"] = (Time.now.utc - (24 * 60 * 60)).iso8601
            response["time"]["1.3.0"] = (Time.now.utc - (10 * 24 * 60 * 60)).iso8601
            response.to_json
          end

          it "never probes the version the cooldown excludes" do
            expect(resolver.latest_resolvable_version.to_s).to eq("1.1.3")
            expect(commands.grep(/@1\.2\.0/)).to be_empty
          end
        end

        context "when this is a security update" do
          let(:security_updates_only) { true }

          it "keeps the target, because the window is bypassed" do
            expect(resolver.latest_resolvable_version.to_s).to eq("1.3.0")
          end
        end

        context "when a different pnpm error occurs" do
          before do
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
              Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: "ERR_PNPM_OTHER", error_context: {})
            )
          end

          it "lets the version through as before" do
            expect(resolver.latest_resolvable_version.to_s).to eq("1.3.0")
          end
        end

        context "with a Dependabot cooldown" do
          let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 3) }
          let(:pnpm_version) { "12.10.1" }
          let(:blocked_versions) { [] }
          let(:release_age_probes) { commands.grep(/--lockfile-only/) }

          before do
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:pnpm_version)
              .and_return(Dependabot::NpmAndYarn::Version.new(pnpm_version))
          end

          it "runs the probe under the lockfile updater's release-age gate" do
            resolver.latest_resolvable_version

            expect(release_age_probes).to include(
              a_string_matching(/\Aupdate left-pad@1\.3\.0 --lockfile-only .*--config\.minimum-release-age=4320/)
            )
          end

          context "when pnpm is too old to support the window" do
            let(:pnpm_version) { "10.15.0" }

            it "leaves the probe unchanged" do
              resolver.latest_resolvable_version

              expect(commands).to include("update left-pad@1.3.0 --lockfile-only")
            end
          end

          context "when pnpm-workspace.yaml already sets a window at least as long" do
            let(:dependency_files) do
              super() + [
                Dependabot::DependencyFile.new(name: "pnpm-workspace.yaml", content: "minimumReleaseAge: 10080\n")
              ]
            end

            it "leaves the longer window to pnpm" do
              resolver.latest_resolvable_version

              expect(release_age_probes).not_to include(a_string_matching(/--config\.minimum-release-age=/))
            end
          end

          context "when pnpm-workspace.yaml sets a window pnpm cannot read as a number" do
            let(:dependency_files) do
              super() + [
                Dependabot::DependencyFile.new(name: "pnpm-workspace.yaml", content: "minimumReleaseAge: soon\n")
              ]
            end

            it "does not override it" do
              resolver.latest_resolvable_version

              expect(release_age_probes).not_to include(a_string_matching(/--config\.minimum-release-age=/))
            end
          end

          context "when pnpm 10 reads a longer window from .npmrc" do
            let(:pnpm_version) { "10.16.0" }
            let(:dependency_files) do
              super() + [Dependabot::DependencyFile.new(name: ".npmrc", content: "minimum-release-age=20160\n")]
            end

            it "does not weaken it" do
              resolver.latest_resolvable_version

              expect(release_age_probes).not_to include(a_string_matching(/--config\.minimum-release-age=/))
            end
          end

          context "when this is a security update" do
            let(:security_updates_only) { true }

            it "bypasses the window, as the lockfile updater does" do
              resolver.latest_resolvable_version

              expect(release_age_probes).to include(
                a_string_matching(/\Aupdate left-pad@1\.3\.0 --lockfile-only --config\.minimum-release-age=0/)
              )
            end
          end

          context "when the window trips the verification of existing lockfile entries" do
            let(:pnpm_version) { "11.0.0" }

            before do
              violation = "ERR_PNPM_MINIMUM_RELEASE_AGE_VIOLATION  The lockfile entries failed verification"
              allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, **|
                commands << command
                next "" unless command.include?("--config.minimum-release-age=")

                raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: violation, error_context: {})
              end
            end

            it "retries the probe without the age override" do
              expect(resolver.latest_resolvable_version.to_s).to eq("1.3.0")
              expect(release_age_probes).to include(a_string_matching(/--config\.minimum-release-age=4320/))
              expect(commands).to include("update left-pad@1.3.0 --lockfile-only")
            end
          end
        end
      end
    end
  end

  describe "#latest_version_resolvable_with_full_unlock?" do
    subject { resolver.latest_version_resolvable_with_full_unlock? }

    context "when updating a tightly coupled monorepo dep with npm 6" do
      let(:project_name) { "npm6/no_lockfile" }
      let(:latest_allowable_version) { Gem::Version.new("2.5.21") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "vue",
          version: nil,
          requirements: [{
            file: "package.json",
            requirement: "2.5.20",
            groups: ["dependencies"],
            source: { type: "registry", url: "https://registry.npmjs.org" }
          }],
          package_manager: "npm_and_yarn"
        )
      end

      let(:vue_template_compiler_registry_listing_url) do
        "https://registry.npmjs.org/vue-template-compiler"
      end
      let(:vue_template_compiler_registry_response) do
        fixture("npm_responses", "vue-template-compiler.json")
      end
      let(:vue_registry_listing_url) { "https://registry.npmjs.org/vue" }
      let(:vue_registry_response) do
        fixture("npm_responses", "vue.json")
      end

      before do
        stub_request(:get, vue_template_compiler_registry_listing_url)
          .to_return(status: 200, body: vue_template_compiler_registry_response)
        stub_request(
          :get,
          vue_template_compiler_registry_listing_url + "/latest"
        ).to_return(status: 200, body: "{}")
        stub_request(:get, vue_registry_listing_url)
          .to_return(status: 200, body: vue_registry_response)
        stub_request(:get, vue_registry_listing_url + "/latest")
          .to_return(status: 200, body: "{}")
      end

      context "with other parts of the monorepo present" do
        let(:manifest_fixture_name) { "monorepo_dep_multiple.json" }

        it { is_expected.to be(true) }

        context "when a required monorepo companion is cooling down" do
          let(:project_name) { "npm6/monorepo_dep_multiple_no_lockfile" }
          let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7) }
          let(:vue_template_compiler_registry_response) do
            response = JSON.parse(super())
            response["time"]["2.5.21"] = (Time.now.utc - (24 * 60 * 60)).iso8601
            response.to_json
          end

          it { is_expected.to be(false) }

          context "when resolving a security update" do
            let(:security_updates_only) { true }

            it { is_expected.to be(true) }
          end
        end
      end
    end

    context "when updating a dependency that is a peer requirement with npm 6" do
      let(:project_name) { "npm6/peer_dependency" }
      let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "react",
          version: "15.2.0",
          package_manager: "npm_and_yarn",
          requirements: [{
            file: "package.json",
            requirement: "^15.2.0",
            groups: ["dependencies"],
            source: { type: "registry", url: "https://registry.npmjs.org" }
          }]
        )
      end

      it { is_expected.to be(true) }

      context "when dealing with multiple dependencies" do
        let(:project_name) { "npm6/peer_dependency_multiple" }
        let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react",
            version: "0.14.2",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "0.14.2",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        let(:react_modal_registry_listing_url) do
          "https://registry.npmjs.org/react-modal"
        end
        let(:react_modal_registry_response) do
          fixture("npm_responses", "react-modal.json")
        end

        before do
          stub_request(:get, react_modal_registry_listing_url)
            .to_return(status: 200, body: react_modal_registry_response)
          stub_request(:get, react_modal_registry_listing_url + "/latest")
            .to_return(status: 200, body: "{}")
        end

        # Support for React 16 gets added to react-modal after a new peer
        # dependency on react-dom is added. Dependabot doesn't know how to
        # handle updating packages with multiple peer dependencies, so bails.
        it { is_expected.to be(false) }
      end
    end

    context "with updating a dependency with a peer requirement with npm 6" do
      let(:project_name) { "npm6/peer_dependency" }
      let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "react-dom",
          version: "15.2.0",
          package_manager: "npm_and_yarn",
          requirements: [{
            file: "package.json",
            requirement: "^15.2.0",
            groups: ["dependencies"],
            source: { type: "registry", url: "https://registry.npmjs.org" }
          }]
        )
      end

      it { is_expected.to be(false) }
    end

    context "when updating a tightly coupled monorepo dep with npm 8" do
      let(:project_name) { "npm8/monorepo_dep_multiple" }
      let(:latest_allowable_version) { Gem::Version.new("2.5.21") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "vue",
          version: nil,
          requirements: [{
            file: "package.json",
            requirement: "2.5.20",
            groups: ["dependencies"],
            source: { type: "registry", url: "https://registry.npmjs.org" }
          }],
          package_manager: "npm_and_yarn"
        )
      end

      let(:vue_template_compiler_registry_listing_url) do
        "https://registry.npmjs.org/vue-template-compiler"
      end
      let(:vue_template_compiler_registry_response) do
        fixture("npm_responses", "vue-template-compiler.json")
      end
      let(:vue_registry_listing_url) { "https://registry.npmjs.org/vue" }
      let(:vue_registry_response) do
        fixture("npm_responses", "vue.json")
      end

      before do
        stub_request(:get, vue_template_compiler_registry_listing_url)
          .to_return(status: 200, body: vue_template_compiler_registry_response)
        stub_request(
          :get,
          vue_template_compiler_registry_listing_url + "/latest"
        ).to_return(status: 200, body: "{}")
        stub_request(:get, vue_registry_listing_url)
          .to_return(status: 200, body: vue_registry_response)
        stub_request(:get, vue_registry_listing_url + "/latest")
          .to_return(status: 200, body: "{}")
      end

      context "with other parts of the monorepo present" do
        it { is_expected.to be(true) }
      end
    end

    context "when updating a dependency that is a peer requirement with npm 8" do
      let(:project_name) { "npm8/peer_dependency_multiple" }
      let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "react",
          version: "15.2.0",
          package_manager: "npm_and_yarn",
          requirements: [{
            file: "package.json",
            requirement: "^15.2.0",
            groups: ["dependencies"],
            source: { type: "registry", url: "https://registry.npmjs.org" }
          }]
        )
      end

      it { is_expected.to be(true) }

      context "when dealing with multiple dependencies" do
        let(:project_name) { "npm8/peer_dependency_multiple" }
        let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react",
            version: "0.14.2",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "0.14.2",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        let(:react_modal_registry_listing_url) do
          "https://registry.npmjs.org/react-modal"
        end
        let(:react_modal_registry_response) do
          fixture("npm_responses", "react-modal.json")
        end

        before do
          stub_request(:get, react_modal_registry_listing_url)
            .to_return(status: 200, body: react_modal_registry_response)
          stub_request(:get, react_modal_registry_listing_url + "/latest")
            .to_return(status: 200, body: "{}")
        end

        # Support for React 16 gets added to react-modal after a new peer
        # dependency on react-dom is added. Dependabot doesn't know how to
        # handle updating packages with multiple peer dependencies, so bails.
        it { is_expected.to be(true) }
      end
    end

    context "when updating a dependency with a peer requirement with npm 8" do
      let(:project_name) { "npm8/peer_dependency" }
      let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "react-dom",
          version: "15.2.0",
          package_manager: "npm_and_yarn",
          requirements: [{
            file: "package.json",
            requirement: "^15.2.0",
            groups: ["dependencies"],
            source: { type: "registry", url: "https://registry.npmjs.org" }
          }]
        )
      end

      it { is_expected.to be(true) }

      context "when running on npm 12" do
        before do
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:npm_version)
            .and_return(Dependabot::NpmAndYarn::Version.new("12.2.0"))
        end

        it "includes allow flags in the check command" do
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_npm_command) do |cmd|
            expect(cmd).to include("--allow-git=all")
            expect(cmd).to include("--allow-remote=all")
            ""
          end

          expect(resolver.latest_version_resolvable_with_full_unlock?).to be(true)
        end
      end
    end
  end

  describe "#dependency_updates_from_full_unlock" do
    subject { resolver.dependency_updates_from_full_unlock }

    context "with updating a tightly coupled monorepo dep with npm 6" do
      let(:project_name) { "npm6/no_lockfile" }
      let(:latest_allowable_version) { Gem::Version.new("2.5.21") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "vue",
          version: nil,
          requirements: [{
            file: "package.json",
            requirement: "2.5.20",
            groups: ["dependencies"],
            source: { type: "registry", url: "https://registry.npmjs.org" }
          }],
          package_manager: "npm_and_yarn"
        )
      end

      let(:vue_template_compiler_registry_listing_url) do
        "https://registry.npmjs.org/vue-template-compiler"
      end
      let(:vue_template_compiler_registry_response) do
        fixture("npm_responses", "vue-template-compiler.json")
      end
      let(:vue_registry_listing_url) { "https://registry.npmjs.org/vue" }
      let(:vue_registry_response) do
        fixture("npm_responses", "vue.json")
      end

      before do
        stub_request(:get, vue_template_compiler_registry_listing_url)
          .to_return(status: 200, body: vue_template_compiler_registry_response)
        stub_request(
          :get,
          vue_template_compiler_registry_listing_url + "/latest"
        ).to_return(status: 200, body: "{}")
        stub_request(:get, vue_registry_listing_url)
          .to_return(status: 200, body: vue_registry_response)
        stub_request(:get, vue_registry_listing_url + "/latest")
          .to_return(status: 200, body: "{}")
      end

      context "with other parts of the monorepo present" do
        let(:project_name) { "npm6/monorepo_dep_multiple_no_lockfile" }

        it "gets the right list of dependencies to update" do
          expect(resolver.dependency_updates_from_full_unlock)
            .to contain_exactly(
              {
                dependency: Dependabot::Dependency.new(
                  name: "vue",
                  version: Dependabot::NpmAndYarn::Version.new("2.5.20"),
                  package_manager: "npm_and_yarn",
                  requirements: [{
                    file: "package.json",
                    requirement: "2.5.20",
                    groups: ["dependencies"],
                    source: nil
                  }]
                ),
                version: Dependabot::NpmAndYarn::Version.new("2.5.21"),
                previous_version: "2.5.20"
              },
              {
                dependency: Dependabot::Dependency.new(
                  name: "vue-template-compiler",
                  version: Dependabot::NpmAndYarn::Version.new("2.5.20"),
                  package_manager: "npm_and_yarn",
                  requirements: [{
                    file: "package.json",
                    requirement: "2.5.20",
                    groups: ["dependencies"],
                    source: nil
                  }]
                ),
                version: Dependabot::NpmAndYarn::Version.new("2.5.21"),
                previous_version: "2.5.20"
              }
            )
        end
      end
    end

    context "when updating a dependency that is a peer requirement with npm 6" do
      let(:project_name) { "npm6/peer_dependency" }
      let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "react",
          version: "15.2.0",
          package_manager: "npm_and_yarn",
          requirements: [{
            file: "package.json",
            requirement: "^15.2.0",
            groups: ["dependencies"],
            source: { type: "registry", url: "https://registry.npmjs.org" }
          }]
        )
      end

      it "gets the right list of dependencies to update" do
        expect(resolver.dependency_updates_from_full_unlock)
          .to contain_exactly(
            {
              dependency: Dependabot::Dependency.new(
                name: "react",
                version: "15.2.0",
                package_manager: "npm_and_yarn",
                requirements: [{
                  file: "package.json",
                  requirement: "^15.2.0",
                  groups: ["dependencies"],
                  source: { type: "registry", url: "https://registry.npmjs.org" }
                }]
              ),
              version: Dependabot::NpmAndYarn::Version.new("16.3.1"),
              previous_version: "15.2.0"
            },
            {
              dependency: Dependabot::Dependency.new(
                name: "react-dom",
                version: "15.2.0",
                package_manager: "npm_and_yarn",
                requirements: [{
                  file: "package.json",
                  requirement: "^15.2.0",
                  groups: ["dependencies"],
                  source: { type: "registry", url: "https://registry.npmjs.org" }
                }]
              ),
              version: Dependabot::NpmAndYarn::Version.new("16.6.0"),
              previous_version: "15.2.0"
            }
          )
      end
    end

    context "when updating a dependency that is a peer requirement with npm 8" do
      let(:project_name) { "npm8/peer_dependency" }
      let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "react",
          version: "15.2.0",
          package_manager: "npm_and_yarn",
          requirements: [{
            file: "package.json",
            requirement: "^15.2.0",
            groups: ["dependencies"],
            source: { type: "registry", url: "https://registry.npmjs.org" }
          }]
        )
      end

      it "gets the right list of dependencies to update" do
        expect(resolver.dependency_updates_from_full_unlock)
          .to contain_exactly(
            {
              dependency: Dependabot::Dependency.new(
                name: "react",
                version: "15.2.0",
                package_manager: "npm_and_yarn",
                requirements: [{
                  file: "package.json",
                  requirement: "^15.2.0",
                  groups: ["dependencies"],
                  source: { type: "registry", url: "https://registry.npmjs.org" }
                }]
              ),
              version: Dependabot::NpmAndYarn::Version.new("16.3.1"),
              previous_version: "15.2.0"
            }
          )
      end
    end

    context "when updating a nested dependency that is a peer requirement with yarn" do
      let(:project_name) { "yarn/peer_dependency_nested" }
      let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "react",
          version: "15.6.2",
          package_manager: "npm_and_yarn",
          requirements: [{
            file: "packages/package1/package.json",
            requirement: "15.6.2",
            groups: ["dependencies"],
            source: { type: "registry", url: "https://registry.yarnpkg.com" }
          }]
        )
      end
      let(:react_dom_registry_listing_url) do
        "https://registry.yarnpkg.com/react-dom"
      end

      it "gets the right list of dependencies to update" do
        expect(resolver.dependency_updates_from_full_unlock)
          .to contain_exactly(
            {
              dependency: Dependabot::Dependency.new(
                name: "react",
                version: "15.6.2",
                package_manager: "npm_and_yarn",
                requirements: [{
                  file: "packages/package1/package.json",
                  requirement: "15.6.2",
                  groups: ["dependencies"],
                  source: { type: "registry", url: "https://registry.yarnpkg.com" }
                }]
              ),
              version: Dependabot::NpmAndYarn::Version.new("16.3.1"),
              previous_version: "15.6.2"
            },
            {
              dependency: Dependabot::Dependency.new(
                name: "react-dom",
                version: "15.6.2",
                package_manager: "npm_and_yarn",
                requirements: [{
                  file: "packages/package1/package.json",
                  requirement: "15.6.2",
                  groups: ["dependencies"],
                  source: { type: "registry", url: "https://registry.yarnpkg.com" }
                }]
              ),
              version: Dependabot::NpmAndYarn::Version.new("16.6.0"),
              previous_version: "15.6.2"
            }
          )
      end
    end

    context "when updating a nested dependency that is a peer requirement in a monorepo with yarn" do
      let(:project_name) { "yarn/peer_dependency_monorepo" }
      let(:latest_allowable_version) { Gem::Version.new("16.3.1") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "react",
          version: "15.6.2",
          package_manager: "npm_and_yarn",
          requirements: [{
            file: "packages/package1/package.json",
            requirement: "15.6.2",
            groups: ["dependencies"],
            source: { type: "registry", url: "https://registry.yarnpkg.com" }
          }]
        )
      end
      let(:react_dom_registry_listing_url) do
        "https://registry.yarnpkg.com/react-dom"
      end

      it "gets the right list of dependencies to update" do
        expect(resolver.dependency_updates_from_full_unlock)
          .to contain_exactly(
            {
              dependency: Dependabot::Dependency.new(
                name: "react",
                version: "15.6.2",
                package_manager: "npm_and_yarn",
                requirements: [{
                  file: "packages/package1/package.json",
                  requirement: "15.6.2",
                  groups: ["dependencies"],
                  source: { type: "registry", url: "https://registry.yarnpkg.com" }
                }]
              ),
              version: Dependabot::NpmAndYarn::Version.new("16.3.1"),
              previous_version: "15.6.2"
            },
            {
              dependency: Dependabot::Dependency.new(
                name: "react-dom",
                version: "15.6.2",
                package_manager: "npm_and_yarn",
                requirements: [{
                  file: "packages/package1/package.json",
                  requirement: "15.6.2",
                  groups: ["dependencies"],
                  source: { type: "registry", url: "https://registry.yarnpkg.com" }
                }]
              ),
              version: Dependabot::NpmAndYarn::Version.new("16.6.0"),
              previous_version: "15.6.2"
            }
          )
      end
    end

    context "when updating duplicate nested dependencies with peer requirements" do
      let(:project_name) { "npm6/peer_dependency_duplicate_nested_no_lockfile" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "react",
          version: nil,
          package_manager: "npm_and_yarn",
          requirements: [{
            file: "packages/package1/package.json",
            requirement: "15.6.2",
            groups: ["dependencies"],
            source: nil
          }, {
            file: "packages/package2/package.json",
            requirement: "15.6.2",
            groups: ["dependencies"],
            source: nil
          }]
        )
      end
      let(:latest_allowable_version) { Gem::Version.new("16.3.1") }

      it "gets the right list of dependencies to update" do
        resolved_dependencies = resolver.dependency_updates_from_full_unlock
        react = resolved_dependencies.find { |d| d[:dependency].name == "react" }
        expect(react[:dependency].requirements).to contain_exactly(
          {
            file: "packages/package1/package.json",
            requirement: "15.6.2",
            groups: ["dependencies"],
            source: nil
          },
          {
            file: "packages/package2/package.json",
            requirement: "15.6.2",
            groups: ["dependencies"],
            source: nil
          }
        )

        # With npm 10.9.3's improved peer dependency resolution,
        # react-dom is no longer required to be updated when updating react
        expect(resolved_dependencies.length).to eq(1)
        expect(resolved_dependencies.first[:dependency].name).to eq("react")
      end
    end

    describe "#dependency_updates_from_full_unlock resolves previous version" do
      subject do
        resolver.dependency_updates_from_full_unlock.first[:previous_version]
      end

      let(:project_name) { "npm6/exact_version_requirements_no_lockfile" }

      let(:latest_allowable_version) { Gem::Version.new("1.1.1") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "chalk",
          version: nil,
          package_manager: "npm_and_yarn",
          requirements: [{
            file: "package.json",
            requirement: "0.3.0",
            groups: ["dependencies"],
            source: { type: "registry", url: "https://registry.npmjs.org" }
          }]
        )
      end

      let(:listing_url) do
        "https://registry.npmjs.org/chalk"
      end
      let(:response) do
        fixture("npm_responses", "chalk.json")
      end

      before do
        stub_request(:get, listing_url)
          .to_return(status: 200, body: response)
        stub_request(:get, listing_url + "/latest")
          .to_return(status: 200, body: "{}")
      end

      it { is_expected.to eq("0.3.0") }
    end

    describe "#latest_resolvable_previous_version" do
      subject(:lrv) do
        resolver.latest_resolvable_previous_version(latest_allowable_version)
      end

      let(:project_name) { "npm6/exact_version_requirements_no_lockfile" }

      describe "when version requirement is exact" do
        let(:latest_allowable_version) { Gem::Version.new("1.1.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "chalk",
            version: nil,
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "0.3.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        let(:listing_url) do
          "https://registry.npmjs.org/chalk"
        end
        let(:response) do
          fixture("npm_responses", "chalk.json")
        end

        before do
          stub_request(:get, listing_url)
            .to_return(status: 200, body: response)
          stub_request(:get, listing_url + "/latest")
            .to_return(status: 200, body: "{}")
        end

        it { is_expected.to eq("0.3.0") }
      end

      describe "when version requirement is missing a patch" do
        let(:latest_allowable_version) { Gem::Version.new("15.6.2") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react",
            version: nil,
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "15.3",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        let(:listing_url) do
          "https://registry.npmjs.org/react"
        end
        let(:response) do
          fixture("npm_responses", "react.json")
        end

        before do
          stub_request(:get, listing_url)
            .to_return(status: 200, body: response)
          stub_request(:get, listing_url + "/latest")
            .to_return(status: 200, body: "{}")
        end

        it { is_expected.to eq("15.3.2") }
      end

      describe "with multiple version requirements" do
        let(:latest_allowable_version) { Gem::Version.new("15.6.2") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react",
            version: nil,
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^15.4.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }, {
              file: "other/package.json",
              requirement: "< 15.0.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        let(:listing_url) do
          "https://registry.npmjs.org/react"
        end
        let(:response) do
          fixture("npm_responses", "react.json")
        end

        before do
          stub_request(:get, listing_url)
            .to_return(status: 200, body: response)
          stub_request(:get, listing_url + "/latest")
            .to_return(status: 200, body: "{}")
        end

        it "picks the lowest requirements max version" do
          expect(lrv).to eq("0.14.9")
        end
      end

      describe "when version requirement has a caret" do
        let(:latest_allowable_version) { Gem::Version.new("1.8.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "etag",
            version: nil,
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^1.1.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        let(:listing_url) do
          "https://registry.npmjs.org/etag"
        end
        let(:response) do
          fixture("npm_responses", "etag.json")
        end

        before do
          stub_request(:get, listing_url)
            .to_return(status: 200, body: response)
          stub_request(:get, listing_url + "/latest")
            .to_return(status: 200, body: "{}")
        end

        it { is_expected.to eq("1.7.0") }
      end

      describe "when all versions are deprecated" do
        let(:latest_allowable_version) { Gem::Version.new("1.8.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "etag",
            version: nil,
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^1.1.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        let(:listing_url) do
          "https://registry.npmjs.org/etag"
        end
        let(:response) do
          fixture("npm_responses", "etag_deprecated.json")
        end

        before do
          stub_request(:get, listing_url)
            .to_return(status: 200, body: response)
          stub_request(:get, listing_url + "/latest")
            .to_return(status: 200, body: "{}")
        end

        it { is_expected.to eq("1.7.0") }
      end

      describe "when current version requirement is deprecated" do
        let(:latest_allowable_version) { Gem::Version.new("15.6.2") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "react",
            version: nil,
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^0.7.1",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        let(:listing_url) do
          "https://registry.npmjs.org/react"
        end
        let(:response) do
          fixture("npm_responses", "react.json")
        end

        before do
          stub_request(:get, listing_url)
            .to_return(status: 200, body: response)
          stub_request(:get, listing_url + "/latest")
            .to_return(status: 200, body: "{}")
        end

        it { is_expected.to eq("0.7.1") }
      end

      context "when the resolved previous version is the same as the updated" do
        let(:latest_allowable_version) { Gem::Version.new("0.3.0") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "chalk",
            version: nil,
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "0.3.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        let(:listing_url) do
          "https://registry.npmjs.org/chalk"
        end
        let(:response) do
          fixture("npm_responses", "chalk.json")
        end

        before do
          stub_request(:get, listing_url)
            .to_return(status: 200, body: response)
          stub_request(:get, listing_url + "/latest")
            .to_return(status: 200, body: "{}")
        end

        it { is_expected.to be_nil }

        context "when the updated version is a string" do
          let(:latest_allowable_version) { "0.3.0" }

          it { is_expected.to be_nil }
        end
      end

      context "when the dependency has a previous version" do
        let(:latest_allowable_version) { Gem::Version.new("1.1.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "chalk",
            version: "0.2.0",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: "^0.2.0",
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        it { is_expected.to eq("0.2.0") }
      end

      context "when the previous version is a git sha" do
        let(:latest_allowable_version) { Gem::Version.new("1.1.1") }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "chalk",
            version: "9ec4acec6abd23f9b23e33b1171e50d41953f00d",
            package_manager: "npm_and_yarn",
            requirements: [{
              file: "package.json",
              requirement: nil,
              groups: ["dependencies"],
              source: { type: "registry", url: "https://registry.npmjs.org" }
            }]
          )
        end

        it { is_expected.to eq("9ec4acec6abd23f9b23e33b1171e50d41953f00d") }
      end
    end
  end

  describe "integration with npm8 checker and registry override" do
    let(:project_name) { "npm8/simple" }
    let(:latest_allowable_version) { Gem::Version.new("4.17.21") }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "lodash",
        version: "4.17.0",
        package_manager: "npm_and_yarn",
        requirements: [{
          file: "package.json",
          requirement: "^4.17.0",
          groups: ["dependencies"],
          source: { type: "registry", url: "https://registry.npmjs.org" }
        }]
      )
    end

    before do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_return("npm install successful")
    end

    context "when registry override is configured" do
      let(:credentials) do
        [Dependabot::Credential.new(
          {
            "type" => "npm_registry",
            "registry" => "https://artifactory.example.com/artifactory/api/npm/npm/",
            "replaces-base" => true,
            "token" => "auth-token"
          }
        )]
      end

      it "does not pass the Corepack registry override to the npm command" do
        resolver.send(:run_npm8_checker, version: "4.17.21")

        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
          .with(
            anything, # The actual command
            hash_including(
              env: nil
            )
          )
      end
    end

    context "when no registry override is needed" do
      let(:credentials) { [] }

      it "calls npm command without env variables" do
        resolver.send(:run_npm8_checker, version: "4.17.21")

        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
          .with(
            anything, # The actual command
            hash_including(
              env: nil
            )
          )
      end
    end
  end
end
