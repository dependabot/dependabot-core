# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/cargo/update_checker/latest_version_finder"
require_relative "../../../support/crates_index"

RSpec.describe Dependabot::Cargo::UpdateChecker::LatestVersionFinder do
  let(:crates_index_url) { CratesIndex.url(dependency_name) }
  let(:crates_response) { fixture("crates_io_responses", crates_fixture_name) }
  let(:crates_index_response) { CratesIndex.response_from_api(dependency_name, crates_response) }
  let(:crates_fixture_name) { "#{dependency_name}.json" }
  let(:ignored_versions) { [] }
  let(:raise_on_ignored) { false }
  let(:security_advisories) { [] }
  let(:finder) do
    described_class.new(
      dependency: dependency,
      dependency_files: dependency_files,
      credentials: credentials,
      ignored_versions: ignored_versions,
      raise_on_ignored: raise_on_ignored,
      security_advisories: security_advisories,
      cooldown_options: cooldown_options
    )
  end
  let(:cooldown_options) { nil }
  let(:credentials) do
    [{
      "type" => "git_source",
      "host" => "github.com",
      "username" => "x-access-token",
      "password" => "token"
    }]
  end
  let(:dependency_files) do
    [
      Dependabot::DependencyFile.new(
        name: "Cargo.toml",
        content: fixture("manifests", manifest_fixture_name)
      ),
      Dependabot::DependencyFile.new(
        name: "Cargo.lock",
        content: fixture("lockfiles", lockfile_fixture_name)
      )
    ]
  end
  let(:manifest_fixture_name) { "bare_version_specified" }
  let(:lockfile_fixture_name) { "bare_version_specified" }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: dependency_version,
      requirements: requirements,
      package_manager: "cargo"
    )
  end
  let(:requirements) do
    [{ file: "Cargo.toml", requirement: "0.1.12", groups: [], source: nil }]
  end
  let(:dependency_name) { "time" }
  let(:dependency_version) { "0.1.38" }

  describe "#latest_version" do
    subject(:latest_version) { finder.latest_version }

    before do
      stub_request(:get, crates_index_url).to_return(status: 200, body: crates_index_response)
    end

    it { is_expected.to eq(Gem::Version.new("0.1.40")) }

    context "when the latest version is being ignored" do
      let(:ignored_versions) { [">= 0.1.40, < 2.0"] }

      it { is_expected.to eq(Gem::Version.new("0.1.39")) }
    end

    context "when the crates.io link resolves to a redirect" do
      let(:redirect_url) { "https://index.crates.io/ti/me/Time" }

      before do
        stub_request(:get, crates_index_url)
          .to_return(status: 302, headers: { "Location" => redirect_url })
        stub_request(:get, redirect_url)
          .to_return(status: 200, body: crates_index_response)
      end

      it { is_expected.to eq(Gem::Version.new("0.1.40")) }
    end

    context "when the crates.io link fails at first" do
      before do
        stub_request(:get, crates_index_url)
          .to_raise(Excon::Error::Timeout).then
          .to_return(status: 200, body: crates_index_response)
      end

      it { is_expected.to eq(Gem::Version.new("0.1.40")) }
    end

    context "when the crates link resolves to a 'Not Found' page" do
      before do
        stub_request(:get, crates_index_url).to_return(status: 404)
      end

      it { is_expected.to be_nil }
    end

    context "with cooldown options" do
      let(:cooldown_options) do
        Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7)
      end
      let(:crates_index_response) do
        <<~RESPONSE
          {"name":"time","vers":"0.1.38","yanked":false,"pubtime":"2016-04-11T00:00:00Z"}
          {"name":"time","vers":"0.1.40","yanked":false,"pubtime":"#{Time.now.utc.iso8601}"}
        RESPONSE
      end

      it "uses index pubtime to filter a recent release" do
        expect(latest_version).to eq(Gem::Version.new("0.1.38"))
      end
    end

    context "when the latest version is a pre-release" do
      let(:dependency_name) { "xdg" }
      let(:dependency_version) { "2.0.0" }

      it { is_expected.to eq(Gem::Version.new("2.1.0")) }

      context "when the user wants a pre-release" do
        context "when their current version is a pre-release" do
          let(:dependency_version) { "2.0.0-pre4" }

          it { is_expected.to eq(Gem::Version.new("3.0.0-pre1")) }
        end

        context "when their requirements indicate a preference for pre-releases" do
          let(:requirements) do
            [{
              file: "Cargo.toml",
              requirement: "~2.0.0-pre1",
              groups: ["dependencies"],
              source: nil
            }]
          end

          it { is_expected.to eq(Gem::Version.new("3.0.0-pre1")) }
        end
      end
    end

    context "when raise_on_ignored is set and later versions are allowed" do
      let(:raise_on_ignored) { true }

      it "doesn't raise an error" do
        expect { latest_version }.not_to raise_error
      end
    end

    context "when already on the latest version" do
      let(:dependency_version) { "0.1.40" }

      it { is_expected.to eq(Gem::Version.new("0.1.40")) }

      context "when raise_on_ignored is enabled" do
        let(:raise_on_ignored) { true }

        it "doesn't raise an error" do
          expect { latest_version }.not_to raise_error
        end
      end
    end

    context "when all later versions are being ignored" do
      let(:ignored_versions) { ["> 0.1.38"] }

      it { is_expected.to eq(Gem::Version.new("0.1.38")) }

      context "when raise_on_ignored is enabled" do
        let(:raise_on_ignored) { true }

        it "raises an error" do
          expect { latest_version }.to raise_error(Dependabot::AllVersionsIgnored)
        end
      end
    end

    context "when the dependency version isn't known" do
      let(:dependency_version) { nil }

      context "when raise_on_ignored is enabled" do
        let(:raise_on_ignored) { true }

        it "doesn't raise an error" do
          expect { latest_version }.not_to raise_error
        end
      end
    end
  end

  describe "#fallback_candidates" do
    subject(:fallback_candidates) do
      finder.fallback_candidates(locked_source: locked_source, excluded_version: excluded_version)
    end

    let(:dependency_version) { "2.0.119" }
    let(:requirements) { [] }
    let(:locked_source) { "registry+https://github.com/rust-lang/crates.io-index" }
    let(:excluded_version) { Dependabot::Cargo::Version.new("2.1.0") }
    let(:ignored_versions) { ["= 2.0.122"] }
    let(:cooldown_options) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7) }
    let(:security_advisories) do
      [
        Dependabot::SecurityAdvisory.new(
          dependency_name: dependency_name,
          package_manager: "cargo",
          vulnerable_versions: [Dependabot::Cargo::Requirement.new("= 2.0.123")]
        )
      ]
    end
    let(:crates_index_response) do
      versions = %w(2.0.118 2.0.119 2.0.120 2.0.121 2.0.122 2.0.123 2.0.124 2.0.125 2.0.126-alpha 2.1.0 3.0.9)
      versions.map do |version|
        {
          vers: version,
          yanked: version == "2.0.124",
          pubtime: version == "2.0.125" ? Time.now.utc.iso8601 : "2024-01-01T00:00:00Z"
        }.to_json
      end.join("\n")
    end

    before do
      stub_request(:get, crates_index_url).to_return(status: 200, body: crates_index_response)
    end

    it "returns only eligible releases between the locked and excluded versions, newest first" do
      expect(finder.latest_version.to_s).to eq("3.0.9")

      # Fallback selection should reuse the releases filtered during preflight.
      expect(finder).not_to receive(:available_versions)
      expect(fallback_candidates.map(&:to_s)).to eq(%w(2.0.121 2.0.120))
    end

    context "when there are no eligible intermediate releases" do
      let(:dependency_version) { "2.0.121" }

      it { is_expected.to be_empty }
    end

    context "when the locked version comes from an alternate registry" do
      let(:locked_source) { "sparse+https://registry.example.com/index/" }

      it "does not substitute crates.io metadata" do
        expect(fallback_candidates).to be_empty
        expect(a_request(:get, crates_index_url)).not_to have_been_made
      end
    end

    context "when an ancestor config replaces crates.io" do
      def expect_no_crates_io_metadata(source_override)
        dependency_files << Dependabot::DependencyFile.new(
          name: "../.cargo/config.toml",
          content: "[source.crates-io]\n#{source_override}"
        )

        expect(fallback_candidates).to be_empty
        expect(a_request(:get, crates_index_url)).not_to have_been_made
      end

      it "skips crates.io for a named replacement" do
        expect_no_crates_io_metadata(<<~TOML)
          replace-with = "mirror"

          [source.mirror]
          registry = "sparse+https://registry.example.com/index/"
        TOML
      end

      it "skips crates.io for a local registry" do
        expect_no_crates_io_metadata('local-registry = "local-index"')
      end

      it "skips crates.io for a vendored directory" do
        expect_no_crates_io_metadata('directory = "vendor"')
      end

      it "skips crates.io for an alternate registry" do
        expect_no_crates_io_metadata('registry = "sparse+https://registry.example.com/index/"')
      end

      it "skips crates.io for a git source" do
        expect_no_crates_io_metadata('git = "https://example.com/crates.git"')
      end
    end
  end

  describe "#lowest_security_fix_version" do
    subject(:lowest_security_fix_version) { finder.lowest_security_fix_version }

    before do
      stub_request(:get, crates_index_url).to_return(status: 200, body: crates_index_response)
    end

    let(:dependency_name) { "time" }
    let(:dependency_version) { "0.1.12" }
    let(:security_advisories) do
      [
        Dependabot::SecurityAdvisory.new(
          dependency_name: dependency_name,
          package_manager: "cargo",
          vulnerable_versions: [Dependabot::Cargo::Requirement.new("<= 0.1.18")]
        )
      ]
    end

    it { is_expected.to eq(Gem::Version.new("0.1.19")) }

    context "when the lowest version is being ignored" do
      let(:ignored_versions) { [">= 0.1.18, < 0.1.20"] }

      it { is_expected.to eq(Gem::Version.new("0.1.20")) }
    end

    context "when all versions are being ignored" do
      let(:ignored_versions) { [">= 0"] }

      it "returns nil" do
        expect(lowest_security_fix_version).to be_nil
      end

      context "when raise_on_ignored is enabled" do
        let(:raise_on_ignored) { true }

        it "raises an error" do
          expect { lowest_security_fix_version }.to raise_error(Dependabot::AllVersionsIgnored)
        end
      end
    end

    context "when the lowest fixed version is a pre-release" do
      let(:dependency_name) { "xdg" }
      let(:dependency_version) { "1.0.0" }
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "cargo",
            vulnerable_versions: [Dependabot::Cargo::Requirement.new("<= 2.0.0-pre2")]
          )
        ]
      end

      it { is_expected.to eq(Gem::Version.new("2.0.0")) }

      context "when the user wants a pre-release" do
        context "when their current version is a pre-release" do
          let(:dependency_version) { "2.0.0-pre1" }

          it { is_expected.to eq(Gem::Version.new("2.0.0-pre3")) }
        end

        context "when their requirements indicate a preference for pre-releases" do
          let(:requirements) do
            [{
              file: "Cargo.toml",
              requirement: "~2.0.0-pre1",
              groups: ["dependencies"],
              source: nil
            }]
          end

          it { is_expected.to eq(Gem::Version.new("2.0.0-pre3")) }
        end
      end
    end
  end

  # Tests for sparse registry responses
  describe "Sparse registry response handling" do
    let(:sparse_registry_url) { "https://cargo.cloudsmith.io/honeyankit/test/he/ll/hello-world" }
    let(:sparse_registry_response) { fixture("private_registry_responses", crates_fixture_name) }
    let(:crates_fixture_name) { "#{dependency_name}.json" }

    let(:credentials) do
      [{
        "type" => "cargo_registry",
        "cargo_registry" => "honeyankit-test",
        "url" => "https://cargo.cloudsmith.io/honeyankit/test/",
        "token" => "token"
      }]
    end
    let(:dependency_name) { "hello-world" }
    let(:dependency_version) { "1.0.0" }
    let(:requirements) do
      [{
        file: "Cargo.toml",
        requirement: "1.0.0",
        groups: ["dependencies"],
        source: {
          type: "registry",
          name: "honeyankit-test",
          index: "sparse+https://cargo.cloudsmith.io/honeyankit/test/",
          dl: "https://dl.cloudsmith.io/basic/honeyankit/test/cargo/{crate}-{version}.crate",
          api: "https://cargo.cloudsmith.io/honeyankit/test"
        }
      }]
    end

    describe "#latest_version" do
      subject(:latest_version) { finder.latest_version }

      before do
        stub_request(:get, sparse_registry_url).to_return(status: 200, body: sparse_registry_response)
      end

      it { is_expected.to eq(Gem::Version.new("1.0.1")) }

      context "when the latest version is being ignored" do
        let(:ignored_versions) { [">= 1.0.1, < 2.0"] }

        it { is_expected.to eq(Gem::Version.new("1.0.0")) }
      end

      context "when the sparse registry link resolves to a 'Not Found' page" do
        before do
          stub_request(:get, sparse_registry_url)
            .to_return(status: 404, body: sparse_registry_response)
        end

        let(:crates_fixture_name) { "not_found.json" }

        it { is_expected.to be_nil }
      end

      context "when the latest version is a pre-release" do
        let(:sparse_registry_response) do
          <<~BODY
            {"name": "hello-world", "vers": "1.0.0", "deps": [], "cksum": "b2c263921f1114820f4acc6b542d72bbc859ce7023c5b235346b157074dcccc7", "features": {}, "yanked": false, "links": null}
            {"name": "hello-world", "vers": "2.0.0-pre1", "deps": [], "cksum": "8a55b58def1ecc7aa8590c7078f379ec9a85328363ffb81d4354314b132b95c4", "features": {}, "yanked": false, "links": null}
          BODY
        end

        it { is_expected.to eq(Gem::Version.new("1.0.0")) }

        context "with the user wants a pre-release" do
          let(:requirements) do
            [{
              file: "Cargo.toml",
              requirement: "~2.0.0-pre1",
              groups: ["dependencies"],
              source: {
                type: "registry",
                name: "honeyankit-test",
                index: "sparse+https://cargo.cloudsmith.io/honeyankit/test/",
                dl: "https://dl.cloudsmith.io/basic/honeyankit/test/cargo/{crate}-{version}.crate",
                api: "https://cargo.cloudsmith.io/honeyankit/test"
              }
            }]
          end

          it { is_expected.to eq(Gem::Version.new("2.0.0-pre1")) }
        end
      end

      context "when already on the latest version" do
        let(:dependency_version) { "1.0.1" }

        it { is_expected.to eq(Gem::Version.new("1.0.1")) }
      end

      context "when all later versions are being ignored" do
        let(:ignored_versions) { ["> 1.0.0"] }

        it { is_expected.to eq(Gem::Version.new("1.0.0")) }

        context "with raise_on_ignored" do
          let(:raise_on_ignored) { true }

          it "raises an error" do
            expect { latest_version }.to raise_error(Dependabot::AllVersionsIgnored)
          end
        end
      end
    end

    describe "#lowest_security_fix_version" do
      subject(:lowest_security_fix_version) { finder.lowest_security_fix_version }

      before do
        stub_request(:get, sparse_registry_url).to_return(status: 200, body: sparse_registry_response)
      end

      let(:dependency_name) { "hello-world" }
      let(:dependency_version) { "1.0.0" }
      let(:security_advisories) do
        [
          Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "cargo",
            vulnerable_versions: [Dependabot::Cargo::Requirement.new("<= 1.0.0")]
          )
        ]
      end

      it { is_expected.to eq(Gem::Version.new("1.0.1")) }

      context "when the lowest version is being ignored" do
        let(:ignored_versions) { [">= 1.0.0, < 1.0.1"] }

        it { is_expected.to eq(Gem::Version.new("1.0.1")) }
      end

      context "when all versions are being ignored" do
        let(:ignored_versions) { [">= 0"] }

        it "returns nil" do
          expect(lowest_security_fix_version).to be_nil
        end

        context "with raise_on_ignored" do
          let(:raise_on_ignored) { true }

          it "raises an error" do
            expect { lowest_security_fix_version }.to raise_error(Dependabot::AllVersionsIgnored)
          end
        end
      end

      context "when the lowest fixed version is a pre-release" do
        let(:sparse_registry_response) do
          <<~BODY
            {"name": "hello-world", "vers": "1.0.0", "deps": [], "cksum": "b2c263921f1114820f4acc6b542d72bbc859ce7023c5b235346b157074dcccc7", "features": {}, "yanked": false, "links": null}
            {"name": "hello-world", "vers": "2.0.0", "deps": [], "cksum": "b2c263921f1114820f4acc6b542d72bbc859ce7023c5b235346b157074dcccc8", "features": {}, "yanked": false, "links": null}
            {"name": "hello-world", "vers": "2.0.0-pre1", "deps": [], "cksum": "8a55b58def1ecc7aa8590c7078f379ec9a85328363ffb81d4354314b132b95c4", "features": {}, "yanked": false, "links": null}
            {"name": "hello-world", "vers": "2.0.0-pre2", "deps": [], "cksum": "8a55b58def1ecc7aa8590c7078f379ec9a85328363ffb81d4354314b132b95f6", "features": {}, "yanked": false, "links": null}
            {"name": "hello-world", "vers": "2.0.0-pre3", "deps": [], "cksum": "8a55b58def1ecc7aa8590c7078f379ec9a85328363ffb81d4354314b132b95d6", "features": {}, "yanked": false, "links": null}
          BODY
        end
        let(:security_advisories) do
          [
            Dependabot::SecurityAdvisory.new(
              dependency_name: dependency_name,
              package_manager: "cargo",
              vulnerable_versions: [Dependabot::Cargo::Requirement.new("<= 2.0.0-pre2")]
            )
          ]
        end

        it { is_expected.to eq(Gem::Version.new("2.0.0")) }

        context "with the user wants a pre-release" do
          context "when their current version is a pre-release" do
            let(:dependency_version) { "2.0.0-pre1" }

            it { is_expected.to eq(Gem::Version.new("2.0.0-pre3")) }
          end

          context "when their requirements say they want pre-releases" do
            let(:requirements) do
              [{
                file: "Cargo.toml",
                requirement: "~2.0.0-pre1",
                groups: ["dependencies"],
                source: {
                  type: "registry",
                  name: "honeyankit-test",
                  index: "sparse+https://cargo.cloudsmith.io/honeyankit/test/",
                  dl: "https://dl.cloudsmith.io/basic/honeyankit/test/cargo/{crate}-{version}.crate",
                  api: "https://cargo.cloudsmith.io/honeyankit/test"
                }
              }]
            end

            it { is_expected.to eq(Gem::Version.new("2.0.0-pre3")) }
          end
        end
      end
    end

    describe "#latest_version with cooldown options" do
      subject(:latest_version) { finder.latest_version }

      before do
        stub_request(:get, sparse_registry_url).to_return(status: 200, body: sparse_registry_response)
      end

      let(:cooldown_options) do
        Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7)
      end
      let(:expected_cooldown_options) do
        Dependabot::Package::ReleaseCooldownOptions.new(
          default_days: 7,
          semver_major_days: 7,
          semver_minor_days: 7,
          semver_patch_days: 7,
          include: [],
          exclude: []
        )
      end

      context "when the latest version is released" do
        let(:sparse_registry_response) do
          <<~BODY
            {"name": "hello-world", "vers": "1.0.0", "created_at": "2024-12-02T20:07:38.990663Z", "deps": [], "cksum": "b2c263921f1114820f4acc6b542d72bbc859ce7023c5b235346b157074dcccc7", "features": {}, "yanked": false, "links": null}
            {"name": "hello-world", "vers": "2.0.0", "created_at": "#{Time.now}", "deps": [], "cksum": "8a55b58def1ecc7aa8590c7078f379ec9a85328363ffb81d4354314b132b95c4", "features": {}, "yanked": false, "links": null}
          BODY
        end

        context "when new version is released but it is filtered out due to cooldown period" do
          let(:requirements) do
            [{
              file: "Cargo.toml",
              requirement: "~2.0.0",
              groups: ["dependencies"],
              source: {
                type: "registry",
                name: "honeyankit-test",
                index: "sparse+https://cargo.cloudsmith.io/honeyankit/test/",
                dl: "https://dl.cloudsmith.io/basic/honeyankit/test/cargo/{crate}-{version}.crate",
                api: "https://cargo.cloudsmith.io/honeyankit/test"
              }
            }]
          end

          it { is_expected.to eq(Gem::Version.new("1.0.0")) }
        end

        context "when new version is released but and cooldown is disabled" do
          let(:cooldown_options) { nil }

          let(:requirements) do
            [{
              file: "Cargo.toml",
              requirement: "~2.0.0",
              groups: ["dependencies"],
              source: {
                type: "registry",
                name: "honeyankit-test",
                index: "sparse+https://cargo.cloudsmith.io/honeyankit/test/",
                dl: "https://dl.cloudsmith.io/basic/honeyankit/test/cargo/{crate}-{version}.crate",
                api: "https://cargo.cloudsmith.io/honeyankit/test"
              }
            }]
          end

          it { is_expected.to eq(Gem::Version.new("2.0.0")) }
        end

        context "when the release date is unavailable" do
          let(:sparse_registry_response) do
            <<~BODY
              {"name":"hello-world","vers":"1.0.0","created_at":"2024-12-02T20:07:38.990663Z","deps":[],"cksum":"abc123","features":{},"yanked":false,"links":null}
              {"name":"hello-world","vers":"2.0.0","created_at":null,"deps":[],"cksum":"def456","features":{},"yanked":false,"links":null}
            BODY
          end
          let(:requirements) do
            [{
              file: "Cargo.toml",
              requirement: "~2.0.0",
              groups: ["dependencies"],
              source: {
                type: "registry",
                name: "honeyankit-test",
                index: "sparse+https://cargo.cloudsmith.io/honeyankit/test/",
                dl: "https://dl.cloudsmith.io/basic/honeyankit/test/cargo/{crate}-{version}.crate",
                api: "https://cargo.cloudsmith.io/honeyankit/test"
              }
            }]
          end

          it "allows the release and marks the dependency" do
            expect(latest_version).to eq(Gem::Version.new("2.0.0"))
            expect(dependency.metadata[:cooldown_date_unavailable]).to be(true)
          end
        end
      end
    end
  end
end
