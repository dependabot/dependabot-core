# typed: false
# frozen_string_literal: true

# Sorbet cannot resolve the child-context-only ref fixtures.

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/hex/update_checker"
require "dependabot/errors"
require_common_spec "update_checkers/shared_examples_for_update_checkers"

RSpec.describe Dependabot::Hex::UpdateChecker do
  before do
    stub_request(:get, hex_url).to_return(status: 200, body: hex_response)
  end

  let(:checker) do
    described_class.new(
      dependency: dependency,
      dependency_files: files,
      credentials: credentials,
      ignored_versions: ignored_versions,
      raise_on_ignored: raise_on_ignored,
      update_cooldown: update_cooldown
    )
  end
  let(:update_cooldown) { nil }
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
  let(:ignored_versions) { [] }
  let(:raise_on_ignored) { false }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: version,
      requirements: dependency_requirements,
      package_manager: "hex"
    )
  end
  let(:dependency_name) { "plug" }
  let(:version) { "1.3.0" }
  let(:dependency_requirements) do
    [{ file: "mix.exs", requirement: "~> 1.3.0", groups: [], source: nil }]
  end
  let(:files) { [mixfile, lockfile] }
  let(:mixfile) do
    Dependabot::DependencyFile.new(content: mixfile_body, name: "mix.exs")
  end
  let(:lockfile) do
    Dependabot::DependencyFile.new(content: lockfile_body, name: "mix.lock")
  end
  let(:mixfile_body) { fixture("mixfiles", "minor_version") }
  let(:lockfile_body) { fixture("lockfiles", "minor_version") }
  let(:hex_url) { "https://hex.pm/api/packages/#{dependency_name}" }
  let(:hex_response) do
    fixture("registry_api", "#{dependency_name}_response.json")
  end

  it_behaves_like "an update checker"

  describe "#latest_version" do
    subject(:latest_version) { checker.latest_version }

    before do
      allow(checker).to receive(:latest_resolvable_version)
        .and_return(Gem::Version.new("1.3.5"))
    end

    it { is_expected.to eq(Gem::Version.new("1.7.1")) }

    context "without a lockfile" do
      let(:files) { [mixfile] }

      it { is_expected.to eq(Gem::Version.new("1.7.1")) }

      context "with a requirement specified to 2dp" do
        let(:dependency_requirements) do
          [{ file: "mix.exs", requirement: "~> 1.3", groups: [], source: nil }]
        end
        let(:mixfile_body) { fixture("mixfiles", "major_version") }

        it { is_expected.to eq(Gem::Version.new("1.7.1")) }
      end
    end

    context "when the user wants pre-releases" do
      let(:version) { "1.4.0-rc.0" }

      it { is_expected.to eq(Gem::Version.new("1.8.0-rc.0")) }
    end

    context "when raise_on_ignored is enabled and later versions are allowed" do
      let(:raise_on_ignored) { true }

      it "doesn't raise an error" do
        expect { latest_version }.not_to raise_error
      end
    end

    context "when the user is on the latest version" do
      let(:version) { "1.7.1" }

      it { is_expected.to eq(Gem::Version.new("1.7.1")) }

      context "when raise_on_ignored is enabled" do
        let(:raise_on_ignored) { true }

        it "doesn't raise an error" do
          expect { latest_version }.not_to raise_error
        end
      end
    end

    context "when the current version isn't known" do
      let(:current_version) { nil }

      context "when raise_on_ignored is enabled" do
        let(:raise_on_ignored) { true }

        it "doesn't raise an error" do
          expect { latest_version }.not_to raise_error
        end
      end
    end

    context "when the dependency is a git dependency" do
      let(:dependency_version) { "a1b78a929dac93a52f08db4f2847d76d6cfe39bd" }

      context "when raise_on_ignored is enabled" do
        let(:raise_on_ignored) { true }

        it "doesn't raise an error" do
          expect { latest_version }.not_to raise_error
        end
      end
    end

    context "when the user is ignoring all later versions" do
      let(:ignored_versions) { ["> 1.3.0"] }

      it { is_expected.to eq(Gem::Version.new("1.3.0")) }

      context "when raise_on_ignored is enabled" do
        let(:raise_on_ignored) { true }

        it "raises an error" do
          expect { latest_version }.to raise_error(Dependabot::AllVersionsIgnored)
        end
      end
    end

    context "when the user is ignoring the latest version" do
      let(:ignored_versions) { [">= 1.3.0.a, < 2.0"] }

      it { is_expected.to eq(Gem::Version.new("1.2.6")) }
    end

    context "when the user is ignoring all versions" do
      let(:ignored_versions) { [">= 0, < 99"] }

      it { is_expected.to eq(Gem::Version.new("1.3.5")) }

      context "when raise_on_ignored is enabled" do
        let(:raise_on_ignored) { true }

        it "raises an error" do
          expect { latest_version }.to raise_error(Dependabot::AllVersionsIgnored)
        end
      end
    end

    context "when the dependency doesn't have a requirement" do
      let(:version) { "1.4.0" }
      let(:dependency_requirements) do
        [{ file: "mix.exs", requirement: nil, groups: [], source: nil }]
      end

      it { is_expected.to eq(Gem::Version.new("1.7.1")) }
    end

    context "when the registry 404s" do
      before { stub_request(:get, hex_url).to_return(status: 404) }

      it { is_expected.to eq(Gem::Version.new("1.3.5")) }
    end

    context "with a dependency with a git source" do
      let(:mixfile_body) { fixture("mixfiles", "git_source") }
      let(:lockfile_body) { fixture("lockfiles", "git_source") }

      let(:dependency_name) { "phoenix" }
      let(:version) { "178ce1a2344515e9145599970313fcc190d4b881" }
      let(:dependency_requirements) do
        [{
          file: "mix.exs",
          requirement: "~> 1.3.0",
          groups: [],
          source: {
            type: "git",
            url: "https://github.com/dependabot-fixtures/phoenix.git",
            branch: "master",
            ref: "v1.2.0"
          }
        }]
      end

      before do
        git_url = "https://github.com/dependabot-fixtures/phoenix.git"
        git_header = {
          "content-type" => "application/x-git-upload-pack-advertisement"
        }
        stub_request(:get, git_url + "/info/refs?service=git-upload-pack")
          .with(basic_auth: %w(x-access-token token))
          .to_return(
            status: 200,
            body: fixture("git", "upload_packs", "phoenix"),
            headers: git_header
          )
      end

      it { is_expected.to eq("81705318ff929b2bc3c9c1b637c3f801e7371551") }

      context "with a cooldown period configured" do
        let(:update_cooldown) do
          Dependabot::Package::ReleaseCooldownOptions.new(default_days: 90)
        end

        before do
          allow(checker.send(:git_commit_checker))
            .to receive(:refs_for_tag_with_detail)
            .and_return(
              [
                Dependabot::GitTagWithDetail.new(tag: "v1.3.1", release_date: "2017-01-02"),
                Dependabot::GitTagWithDetail.new(
                  tag: "v1.3.2",
                  release_date: Time.now.strftime("%Y-%m-%d")
                )
              ]
            )
        end

        it "skips the version tag still within its cooldown window" do
          expect(latest_version).to eq("4ba4a733f1412967209bcaa91603c0e85257dcd1")
        end

        context "when there is no cooldown (e.g. a security update)" do
          let(:update_cooldown) { nil }

          it "uses the latest version tag" do
            expect(latest_version).to eq("81705318ff929b2bc3c9c1b637c3f801e7371551")
          end
        end
      end
    end
  end

  describe "#latest_version with cooldown" do
    subject(:latest_version) { checker.latest_version }

    before do
      allow(Time).to receive(:now).and_return(Time.parse("2017-01-23T17:30:00.000Z"))

      allow(checker).to receive(:latest_resolvable_version)
        .and_return(Gem::Version.new("1.3.5"))
    end

    after do
      Dependabot::Experiments.reset!
    end

    let(:update_cooldown) do
      Dependabot::Package::ReleaseCooldownOptions.new(
        default_days: 90,
        semver_major_days: 90,
        semver_minor_days: 90,
        semver_patch_days: 90,
        include: [],
        exclude: []
      )
    end

    it { is_expected.to eq(Gem::Version.new("1.2.2")) }

    context "without a lockfile" do
      let(:files) { [mixfile] }

      it { is_expected.to eq(Gem::Version.new("1.2.2")) }

      context "with a requirement specified to 2dp" do
        let(:dependency_requirements) do
          [{ file: "mix.exs", requirement: "~> 1.3", groups: [], source: nil }]
        end
        let(:mixfile_body) { fixture("mixfiles", "major_version") }

        it { is_expected.to eq(Gem::Version.new("1.2.2")) }
      end
    end

    context "when raise_on_ignored is enabled and later versions are allowed" do
      let(:raise_on_ignored) { true }

      it "doesn't raise an error" do
        expect { latest_version }.not_to raise_error
      end
    end

    context "when the current version isn't known" do
      let(:current_version) { nil }

      context "when raise_on_ignored is enabled" do
        let(:raise_on_ignored) { true }

        it "doesn't raise an error" do
          expect { latest_version }.not_to raise_error
        end
      end
    end

    context "when the dependency is a git dependency" do
      let(:dependency_version) { "a1b78a929dac93a52f08db4f2847d76d6cfe39bd" }

      context "when raise_on_ignored is enabled" do
        let(:raise_on_ignored) { true }

        it "doesn't raise an error" do
          expect { latest_version }.not_to raise_error
        end
      end
    end

    context "when the user is ignoring all later versions" do
      let(:ignored_versions) { ["> 1.1.1"] }

      it { is_expected.to eq(Gem::Version.new("1.1.1")) }

      context "when raise_on_ignored is enabled" do
        let(:raise_on_ignored) { true }

        it "raises an error" do
          expect { latest_version }.to raise_error(Dependabot::AllVersionsIgnored)
        end
      end
    end

    context "when the user is ignoring all versions" do
      let(:ignored_versions) { [">= 0, < 99"] }

      it { is_expected.to eq(Gem::Version.new("1.3.5")) }

      context "when raise_on_ignored is enabled" do
        let(:raise_on_ignored) { true }

        it "raises an error" do
          expect { latest_version }.to raise_error(Dependabot::AllVersionsIgnored)
        end
      end
    end

    context "when the dependency doesn't have a requirement" do
      let(:version) { "1.4.0" }
      let(:dependency_requirements) do
        [{ file: "mix.exs", requirement: nil, groups: [], source: nil }]
      end

      it { is_expected.to eq(Gem::Version.new("1.2.2")) }
    end

    context "when the registry 404s" do
      before { stub_request(:get, hex_url).to_return(status: 404) }

      it { is_expected.to eq(Gem::Version.new("1.3.5")) }
    end

    context "with a dependency with a git source" do
      let(:mixfile_body) { fixture("mixfiles", "git_source") }
      let(:lockfile_body) { fixture("lockfiles", "git_source") }

      let(:dependency_name) { "phoenix" }
      let(:version) { "178ce1a2344515e9145599970313fcc190d4b881" }
      let(:dependency_requirements) do
        [{
          file: "mix.exs",
          requirement: "~> 1.3.0",
          groups: [],
          source: {
            type: "git",
            url: "https://github.com/dependabot-fixtures/phoenix.git",
            branch: "master",
            ref: "v1.2.0"
          }
        }]
      end

      before do
        git_url = "https://github.com/dependabot-fixtures/phoenix.git"
        git_header = {
          "content-type" => "application/x-git-upload-pack-advertisement"
        }
        stub_request(:get, git_url + "/info/refs?service=git-upload-pack")
          .with(basic_auth: %w(x-access-token token))
          .to_return(
            status: 200,
            body: fixture("git", "upload_packs", "phoenix"),
            headers: git_header
          )

        # Without release-date metadata, git-tag cooldown is a no-op, so the
        # dependency still resolves to its latest version tag.
        allow(checker.send(:git_commit_checker))
          .to receive(:refs_for_tag_with_detail)
          .and_return([])
      end

      it { is_expected.to eq("81705318ff929b2bc3c9c1b637c3f801e7371551") }
    end
  end

  describe "#latest_resolvable_version" do
    subject(:latest_resolvable_version) { checker.latest_resolvable_version }

    it { is_expected.to eq(Gem::Version.new("1.3.6")) }

    context "without a lockfile" do
      let(:files) { [mixfile] }
      let(:dependency_name) { "phoenix" }
      let(:version) { "1.2.5" }
      let(:dependency_requirements) do
        [{ file: "mix.exs", requirement: "~> 1.2.1", groups: [], source: nil }]
      end

      it { is_expected.to eq(Gem::Version.new("1.3.5")) }
    end

    context "when the user is ignoring the latest version" do
      let(:ignored_versions) { [">= 1.3.5.a, < 2.0"] }

      it { is_expected.to eq(Gem::Version.new("1.3.4")) }
    end

    context "with a version conflict at the latest version" do
      let(:dependency_name) { "phoenix" }
      let(:version) { "1.2.1" }
      let(:dependency_requirements) do
        [{ file: "mix.exs", requirement: "== 1.2.1", groups: [], source: nil }]
      end

      let(:mixfile_body) { fixture("mixfiles", "exact_version") }
      let(:lockfile_body) { fixture("lockfiles", "exact_version") }

      it { is_expected.to eq(Gem::Version.new("1.2.2")) }
    end

    context "when a subdependency needs updating" do
      let(:dependency_name) { "phoenix" }
      let(:version) { "1.2.5" }
      let(:dependency_requirements) do
        [{ file: "mix.exs", requirement: "~> 1.2.1", groups: [], source: nil }]
      end

      let(:mixfile_body) { fixture("mixfiles", "minor_version") }
      let(:lockfile_body) { fixture("lockfiles", "minor_version") }

      it { is_expected.to be >= Gem::Version.new("1.3.0") }
    end

    context "when the dependency is a transitive dependency" do
      let(:dependency_name) { "plug" }
      let(:version) { "1.10.4" }
      let(:dependency_requirements) { [] }

      let(:mixfile_body) { fixture("mixfiles", "deep_upgrade") }
      let(:lockfile_body) { fixture("lockfiles", "deep_upgrade") }
      let(:hex_response) do
        {
          releases: [
            { version: "1.11.1", inserted_at: "2020-10-18T10:00:00Z" },
            { version: "1.11.0", inserted_at: "2020-10-10T10:00:00Z" },
            { version: "1.10.4", inserted_at: "2020-08-07T10:00:00Z" }
          ]
        }.to_json
      end

      it { is_expected.to eq(Gem::Version.new("1.11.1")) }

      it "doesn't update any requirements" do
        expect(checker.updated_requirements).to eq([])
      end

      context "when the user is ignoring the latest version" do
        let(:ignored_versions) { [">= 1.11.1"] }

        it { is_expected.to eq(Gem::Version.new("1.11.0")) }

        it "uses the allowed version for the updated dependency" do
          updated = checker.updated_dependencies(requirements_to_unlock: :own)
          expect(updated.map(&:version)).to eq(["1.11.0"])
        end
      end

      context "when the latest version is in its cooldown period" do
        let(:update_cooldown) do
          Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7)
        end

        before do
          allow(Time).to receive(:now).and_return(Time.parse("2020-10-20T10:00:00Z"))
        end

        it { is_expected.to eq(Gem::Version.new("1.11.0")) }
      end

      context "when the registry doesn't list any versions" do
        let(:hex_response) { { releases: [] }.to_json }

        it { is_expected.to be > Gem::Version.new("1.10.4") }
      end
    end

    context "with a dependency with a private organization" do
      let(:mixfile_body) { fixture("mixfiles", "private_package") }
      let(:dependency_name) { "example_package_a" }
      let(:version) { "1.0.0" }
      let(:dependency_requirements) do
        [{ file: "mix.exs", requirement: "~> 1.0.0", groups: [], source: nil }]
      end
      let(:lockfile_body) { fixture("lockfiles", "private_package") }

      before { `mix hex.organization deauth dependabot` }

      context "with good credentials" do
        let(:hex_pm_org_token) { ENV.fetch("HEX_PM_ORGANIZATION_TOKEN", nil) }
        let(:credentials) do
          [Dependabot::Credential.new(
            {
              "type" => "git_source",
              "host" => "github.com",
              "username" => "x-access-token",
              "password" => "token"
            }
          ), Dependabot::Credential.new(
            {
              "type" => "hex_organization",
              "organization" => "dependabot",
              "token" => hex_pm_org_token
            }
          )]
        end

        it "returns the expected version" do
          skip("skipped because env var HEX_PM_ORGANIZATION_TOKEN is not set") if hex_pm_org_token.nil?
          expect(latest_resolvable_version).to eq(Gem::Version.new("1.1.0"))
        end
      end

      context "with bad credentials" do
        let(:credentials) do
          [Dependabot::Credential.new(
            {
              "type" => "git_source",
              "host" => "github.com",
              "username" => "x-access-token",
              "password" => "token"
            }
          ), Dependabot::Credential.new(
            {
              "type" => "hex_organization",
              "organization" => "dependabot",
              "token" => "111f6cbeffc6e14c6a884f0111caff3e"
            }
          )]
        end

        it "raises a helpful error" do
          error_class = Dependabot::PrivateSourceAuthenticationFailure
          expect { latest_resolvable_version }
            .to raise_error(error_class) do |error|
              expect(error.source).to eq("dependabot")
            end
        end
      end

      context "with no token" do
        let(:credentials) do
          [Dependabot::Credential.new(
            {
              "type" => "git_source",
              "host" => "github.com",
              "username" => "x-access-token",
              "password" => "token"
            }
          ), Dependabot::Credential.new(
            {
              "type" => "hex_organization",
              "organization" => "dependabot"
            }
          )]
        end

        # This needs to changes to the Elixir helper
        it "raises a helpful error" do
          error_class = Dependabot::PrivateSourceAuthenticationFailure
          expect { latest_resolvable_version }
            .to raise_error(error_class) do |error|
              expect(error.source).to eq("dependabot")
            end
        end
      end

      context "with no credentials" do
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

        # The Elixir process hangs waiting for input in this case. This spec
        # passes as long as we're intelligently timing out.
        it "raises a helpful error" do
          error_class = Dependabot::PrivateSourceAuthenticationFailure
          expect { latest_resolvable_version }
            .to raise_error(error_class) do |error|
              expect(error.source).to eq("dependabot")
            end
        end
      end
    end

    context "with a dependency from a private repo" do
      let(:mixfile_body) { fixture("mixfiles", "private_repo") }
      let(:dependency_name) { "jason" }
      let(:version) { "1.0.0" }
      let(:dependency_requirements) do
        [{ file: "mix.exs", requirement: "~> 1.0.0", groups: [], source: nil }]
      end
      let(:lockfile_body) { fixture("lockfiles", "private_repo") }
      let(:private_registry_url) { "https://dependabot-private.fly.dev" }

      before do
        `mix hex.repo remove dependabot`
      end

      context "with good credentials" do
        let(:credentials) do
          [Dependabot::Credential.new(
            {
              "type" => "hex_repository",
              "repo" => "dependabot",
              "auth_key" => "d6fc2b6n6h7katic6vuq6k5e2csahcm4",
              "url" => private_registry_url
            }
          )]
        end

        before do
          # Mock successful version resolution from private registry
          allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
            .with(hash_including(function: "get_latest_resolvable_version"))
            .and_return("1.1.0")
        end

        it "returns the expected version" do
          expect(latest_resolvable_version).to eq(Dependabot::Hex::Version.new("1.1.0"))
        end
      end

      context "with bad credentials" do
        let(:credentials) do
          [Dependabot::Credential.new(
            {
              "type" => "hex_repository",
              "repo" => "dependabot",
              "auth_key" => "111f6cbeffc6e14c6a884f0111caff3e",
              "url" => private_registry_url
            }
          )]
        end

        before do
          # Mock subprocess to raise authentication failure with bad credentials
          allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
            .with(hash_including(function: "get_latest_resolvable_version"))
            .and_raise(
              Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                message: "Downloading public key for repo \"dependabot\" failed: {:error, :econnrefused}",
                error_context: {}
              )
            )
        end

        it "raises a helpful error" do
          error_class = Dependabot::PrivateSourceAuthenticationFailure

          expect { latest_resolvable_version }
            .to raise_error(error_class) do |error|
              expect(error.source).to eq("dependabot")
            end
        end
      end

      context "with correct public key fingerprint verification" do
        let(:credentials) do
          [Dependabot::Credential.new(
            {
              "type" => "hex_repository",
              "repo" => "dependabot",
              "auth_key" => "d6fc2b6n6h7katic6vuq6k5e2csahcm4",
              "url" => private_registry_url,
              "public_key_fingerprint" => "SHA256:z6VBddQXuo/nbwel0AMqHDAxvYuja4wt4qoQTTl3Ew4="
            }
          )]
        end

        before do
          # Mock successful version resolution with correct fingerprint
          allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
            .with(hash_including(function: "get_latest_resolvable_version"))
            .and_return("1.1.0")
        end

        it "returns the expected version" do
          expect(latest_resolvable_version).to eq(Dependabot::Hex::Version.new("1.1.0"))
        end
      end

      context "with incorrect public key fingerprint verification" do
        let(:credentials) do
          [Dependabot::Credential.new(
            {
              "type" => "hex_repository",
              "repo" => "dependabot",
              "auth_key" => "d6fc2b6n6h7katic6vuq6k5e2csahcm4",
              "url" => private_registry_url,
              "public_key_fingerprint" => "SHA256:incorrectFingerprintValue="
            }
          )]
        end

        before do
          # Mock subprocess to raise fingerprint mismatch error
          allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
            .with(hash_including(function: "get_latest_resolvable_version"))
            .and_raise(
              Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                message: "Public key fingerprint mismatch for repo \"dependabot\"",
                error_context: {}
              )
            )
        end

        it "raises a helpful error" do
          error_class = Dependabot::PrivateSourceAuthenticationFailure

          expect { latest_resolvable_version }
            .to raise_error(error_class) do |error|
              expect(error.source).to eq("dependabot")
            end
        end
      end

      context "when the helper fails to decode the public key (tuple order regression)" do
        let(:credentials) do
          [Dependabot::Credential.new(
            {
              "type" => "hex_repository",
              "repo" => "dependabot",
              "auth_key" => "d6fc2b6n6h7katic6vuq6k5e2csahcm4",
              "url" => private_registry_url
            }
          )]
        end

        before do
          # Simulate the error produced by the Elixir helper when
          # Hex.Repo.get_public_key/1 returns data in the wrong tuple order,
          # causing `key` to be a headers map that :public_key.pem_decode/1
          # cannot decode.
          allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
            .with(hash_including(function: "get_latest_resolvable_version"))
            .and_raise(
              Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                message: 'Failed to decode public key for repo "dependabot"',
                error_context: {}
              )
            )
        end

        it "raises a PrivateSourceAuthenticationFailure error" do
          expect { latest_resolvable_version }
            .to raise_error(Dependabot::PrivateSourceAuthenticationFailure) do |error|
              expect(error.source).to eq("dependabot")
            end
        end
      end

      context "with dependencies on both a private organization and private repo" do
        let(:credentials) do
          [Dependabot::Credential.new(
            {
              "type" => "hex_organization",
              "organization" => "dependabot",
              "token" => "b6294cd1e1cf158e9f65ea6b02a9a1ec"
            }
          ), Dependabot::Credential.new(
            {
              "type" => "hex_repository",
              "repo" => "dependabot",
              "auth_key" => "d6fc2b6n6h7katic6vuq6k5e2csahcm4",
              "url" => private_registry_url
            }
          )]
        end

        before do
          # Mock successful version resolution with both org and repo credentials
          allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
            .with(hash_including(function: "get_latest_resolvable_version"))
            .and_return("1.1.0")
        end

        it "returns the expected version" do
          expect(latest_resolvable_version).to eq(Dependabot::Hex::Version.new("1.1.0"))
        end
      end
    end

    context "with a dependency with a git source" do
      let(:mixfile_body) { fixture("mixfiles", "git_source") }
      let(:lockfile_body) { fixture("lockfiles", "git_source") }

      context "when it is not the dependency we're checking" do
        let(:dependency_name) { "plug" }
        let(:version) { "1.2.0" }
        let(:dependency_requirements) do
          [{ file: "mix.exs", requirement: "1.2.0", groups: [], source: nil }]
        end

        it { is_expected.to be >= Gem::Version.new("1.4.3") }
      end

      context "when it is the dependency we're checking" do
        let(:dependency_name) { "phoenix" }
        let(:version) { "178ce1a2344515e9145599970313fcc190d4b881" }
        let(:dependency_requirements) do
          [{
            file: "mix.exs",
            requirement: nil,
            groups: [],
            source: {
              type: "git",
              url: "https://github.com/dependabot-fixtures/phoenix.git",
              branch: "master",
              ref: ref
            }
          }]
        end

        context "when the dependency has a tag" do
          let(:ref) { "v1.2.0" }

          before do
            git_url = "https://github.com/dependabot-fixtures/phoenix.git"
            git_header = {
              "content-type" => "application/x-git-upload-pack-advertisement"
            }
            stub_request(:get, git_url + "/info/refs?service=git-upload-pack")
              .with(basic_auth: %w(x-access-token token))
              .to_return(
                status: 200,
                body: fixture("git", "upload_packs", "phoenix"),
                headers: git_header
              )
          end

          context "when the dependency can be updated" do
            let(:mixfile_body) do
              fixture("mixfiles", "git_source_tag_can_update")
            end
            let(:lockfile_body) do
              fixture("lockfiles", "git_source_tag_can_update")
            end

            it { is_expected.to eq("81705318ff929b2bc3c9c1b637c3f801e7371551") }
          end

          context "when the dependency can't be updated (because of resolvability)" do
            let(:mixfile_body) do
              fixture("mixfiles", "git_source")
            end
            let(:lockfile_body) do
              fixture("lockfiles", "git_source")
            end

            it { is_expected.to eq("178ce1a2344515e9145599970313fcc190d4b881") }
          end
        end

        context "when the dependency has no tag" do
          let(:ref) { nil }

          context "when the dependency can be updated" do
            let(:mixfile_body) do
              fixture("mixfiles", "git_source_no_tag")
            end
            let(:lockfile_body) do
              fixture("lockfiles", "git_source_no_tag")
            end
            let(:ref) { nil }

            it "updates the dependency" do
              expect(latest_resolvable_version).not_to be_nil
              expect(latest_resolvable_version)
                .not_to eq("178ce1a2344515e9145599970313fcc190d4b881")
              expect(latest_resolvable_version).to match(/^[0-9a-f]{40}$/)
            end
          end

          context "when the dependency is blocked from updating" do
            let(:mixfile_body) do
              fixture("mixfiles", "git_source_no_tag_blocked")
            end
            let(:lockfile_body) do
              fixture("lockfiles", "git_source_no_tag_blocked")
            end
            let(:ref) { nil }

            it { is_expected.to be_nil }
          end
        end
      end
    end

    context "with a mix.exs that opens another file" do
      let(:mixfile_body) { fixture("mixfiles", "loads_file") }
      let(:lockfile_body) { fixture("lockfiles", "exact_version") }

      let(:dependency_name) { "phoenix" }
      let(:version) { "1.2.1" }
      let(:dependency_requirements) do
        [{ file: "mix.exs", requirement: "== 1.2.1", groups: [], source: nil }]
      end

      it { is_expected.to eq(Gem::Version.new("1.2.2")) }
    end

    context "with a mix.exs that evals another file" do
      let(:mixfile_body) do
        fixture("mixfiles", "loads_file_with_eval")
      end
      let(:lockfile_body) { fixture("lockfiles", "exact_version") }
      let(:files) { [mixfile, lockfile, support_file] }
      let(:support_file) do
        Dependabot::DependencyFile.new(
          name: "version",
          content: fixture("support_files", "version"),
          support_file: true
        )
      end

      let(:dependency_name) { "phoenix" }
      let(:version) { "1.2.1" }
      let(:dependency_requirements) do
        [{ file: "mix.exs", requirement: "== 1.2.1", groups: [], source: nil }]
      end

      it { is_expected.to eq(Gem::Version.new("1.2.2")) }
    end

    context "with an umbrella application" do
      let(:mixfile_body) { fixture("mixfiles", "umbrella") }
      let(:lockfile_body) { fixture("lockfiles", "umbrella") }
      let(:files) { [mixfile, lockfile, sub_mixfile1, sub_mixfile2] }
      let(:sub_mixfile1) do
        Dependabot::DependencyFile.new(
          name: "apps/dependabot_business/mix.exs",
          content: fixture("mixfiles", "dependabot_business")
        )
      end
      let(:sub_mixfile2) do
        Dependabot::DependencyFile.new(
          name: "apps/dependabot_web/mix.exs",
          content: fixture("mixfiles", "dependabot_web")
        )
      end

      let(:dependency_name) { "plug" }
      let(:version) { "1.3.6" }
      let(:dependency_requirements) do
        [{
          requirement: "~> 1.3.0",
          file: "apps/dependabot_business/mix.exs",
          groups: [],
          source: nil
        }, {
          requirement: "1.3.6",
          file: "apps/dependabot_web/mix.exs",
          groups: [],
          source: nil
        }]
      end

      it { is_expected.to be >= Gem::Version.new("1.4.3") }
    end

    context "with sub projects" do
      let(:files) { project_dependency_files("umbrella_sub_projects") }

      let(:dependency_name) { "plug" }
      let(:version) { "1.3.6" }
      let(:dependency_requirements) do
        [{
          requirement: "~> 1.3.0",
          file: "apps/dependabot_business/mix.exs",
          groups: [],
          source: nil
        }, {
          requirement: "1.3.6",
          file: "apps/dependabot_web/mix.exs",
          groups: [],
          source: nil
        }]
      end

      it { is_expected.to be >= Gem::Version.new("1.4.3") }
    end
  end

  describe "#latest_resolvable_version_with_no_unlock" do
    subject(:new_version) { checker.latest_resolvable_version_with_no_unlock }

    it { is_expected.to eq(Gem::Version.new("1.3.6")) }

    context "with a dependency with a git source" do
      let(:mixfile_body) { fixture("mixfiles", "git_source") }
      let(:lockfile_body) { fixture("lockfiles", "git_source") }

      context "when it is the dependency we're checking" do
        let(:dependency_name) { "phoenix" }
        let(:version) { "178ce1a2344515e9145599970313fcc190d4b881" }
        let(:dependency_requirements) do
          [{
            file: "mix.exs",
            requirement: nil,
            groups: [],
            source: {
              type: "git",
              url: "https://github.com/dependabot-fixtures/phoenix.git",
              branch: "master",
              ref: ref
            }
          }]
        end

        context "when the dependency has a tag" do
          let(:ref) { "v1.2.0" }

          it { is_expected.to eq("178ce1a2344515e9145599970313fcc190d4b881") }
        end

        context "when the dependency has no tag and it can be updated" do
          let(:mixfile_body) do
            fixture("mixfiles", "git_source_no_tag")
          end
          let(:lockfile_body) do
            fixture("lockfiles", "git_source_no_tag")
          end
          let(:ref) { nil }

          it "updates the dependency" do
            expect(new_version).not_to be_nil
            expect(new_version)
              .not_to eq("178ce1a2344515e9145599970313fcc190d4b881")
            expect(new_version).to match(/^[0-9a-f]{40}$/)
          end
        end

        context "when the dependency is blocked from updating" do
          let(:mixfile_body) do
            fixture("mixfiles", "git_source_no_tag_blocked")
          end
          let(:lockfile_body) do
            fixture("lockfiles", "git_source_no_tag_blocked")
          end
          let(:ref) { nil }

          it { is_expected.to be_nil }
        end
      end
    end
  end

  describe "#updated_requirements" do
    subject { checker.updated_requirements.first }

    before do
      allow(checker)
        .to receive(:latest_resolvable_version)
        .and_return(Gem::Version.new("1.6.0"))
    end

    it "delegates to the RequirementsUpdater" do
      expect(Dependabot::Hex::UpdateChecker::RequirementsUpdater)
        .to receive(:new)
        .with(
          requirements: dependency_requirements,
          updated_source: nil,
          latest_resolvable_version: "1.6.0"
        )
        .and_call_original
      expect(checker.updated_requirements)
        .to eq(
          [{
            file: "mix.exs",
            requirement: "~> 1.6.0",
            groups: [],
            source: nil
          }]
        )
    end

    context "when updating a git source" do
      let(:mixfile_body) do
        fixture("mixfiles", "git_source_tag_can_update")
      end
      let(:lockfile_body) do
        fixture("lockfiles", "git_source_tag_can_update")
      end
      let(:dependency_name) { "phoenix" }
      let(:version) { "178ce1a2344515e9145599970313fcc190d4b881" }
      let(:dependency_requirements) do
        [{
          requirement: nil,
          file: "mix.exs",
          groups: [],
          source: {
            type: "git",
            url: "https://github.com/dependabot-fixtures/phoenix.git",
            branch: "master",
            ref: "v1.2.0"
          }
        }]
      end

      before do
        git_url = "https://github.com/dependabot-fixtures/phoenix.git"
        git_header = {
          "content-type" => "application/x-git-upload-pack-advertisement"
        }
        stub_request(:get, git_url + "/info/refs?service=git-upload-pack")
          .with(basic_auth: %w(x-access-token token))
          .to_return(
            status: 200,
            body: fixture("git", "upload_packs", "phoenix"),
            headers: git_header
          )
      end

      it "delegates to the RequirementsUpdater" do
        expect(Dependabot::Hex::UpdateChecker::RequirementsUpdater)
          .to receive(:new)
          .with(
            requirements: dependency_requirements,
            updated_source: {
              type: "git",
              url: "https://github.com/dependabot-fixtures/phoenix.git",
              branch: "master",
              ref: "v1.3.2"
            },
            latest_resolvable_version: "1.6.0"
          )
          .and_call_original
        expect(checker.updated_requirements)
          .to eq(
            [{
              requirement: nil,
              file: "mix.exs",
              groups: [],
              source: {
                type: "git",
                url: "https://github.com/dependabot-fixtures/phoenix.git",
                branch: "master",
                ref: "v1.3.2"
              }
            }]
          )
      end

      context "with string-keyed source details" do
        let(:dependency_requirements) do
          [{
            requirement: nil,
            file: "mix.exs",
            groups: [],
            source: {
              "type" => "git",
              "url" => "https://github.com/dependabot-fixtures/phoenix.git",
              "branch" => "master",
              "ref" => "v1.2.0",
              "custom" => "preserved"
            }
          }]
        end

        it "preserves the source payload and key style" do
          source = checker.updated_requirements.first.source_hash

          expect(source).to include("ref" => "v1.3.2", "custom" => "preserved")
          expect(source).not_to have_key(:ref)
        end
      end
    end
  end
end
