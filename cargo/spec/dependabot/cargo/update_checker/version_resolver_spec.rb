# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency_file"
require "dependabot/shared_helpers"
require "dependabot/cargo/update_checker/file_preparer"
require "dependabot/cargo/update_checker/version_resolver"

RSpec.describe Dependabot::Cargo::UpdateChecker::VersionResolver do
  subject(:resolver) do
    described_class.new(
      dependency: dependency,
      prepared_dependency_files: dependency_files,
      original_dependency_files: unprepared_dependency_files,
      credentials: credentials
    )
  end

  let(:credentials) do
    [{
      "type" => "git_source",
      "host" => "github.com",
      "username" => "x-access-token",
      "password" => "token"
    }]
  end
  let(:dependency_files) do
    Dependabot::Cargo::UpdateChecker::FilePreparer.new(
      dependency_files: unprepared_dependency_files,
      dependency: dependency,
      unlock_requirement: true
    ).prepared_dependency_files
  end
  let(:unprepared_dependency_files) { [manifest, lockfile] }
  let(:manifest) do
    Dependabot::DependencyFile.new(
      name: "Cargo.toml",
      content: fixture("manifests", manifest_fixture_name)
    )
  end
  let(:lockfile) do
    Dependabot::DependencyFile.new(
      name: "Cargo.lock",
      content: fixture("lockfiles", lockfile_fixture_name)
    )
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
    [{
      file: "Cargo.toml",
      requirement: string_req,
      groups: [],
      source: source
    }]
  end
  let(:dependency_name) { "regex" }
  let(:dependency_version) { "0.1.41" }
  let(:string_req) { "0.1.41" }
  let(:source) { nil }

  describe "latest_resolvable_version" do
    subject(:latest_resolvable_version) { resolver.latest_resolvable_version }

    it { is_expected.to be >= Gem::Version.new("0.2.10") }

    context "without a lockfile" do
      let(:unprepared_dependency_files) { [manifest] }

      it { is_expected.to be >= Gem::Version.new("0.2.10") }

      context "with a template manifest file" do
        let(:manifest_fixture_name) { "template_name" }

        it { is_expected.to be >= Gem::Version.new("0.2.10") }
      end
    end

    context "with a missing dependency" do
      let(:manifest_fixture_name) { "bare_version_specified" }
      let(:lockfile_fixture_name) { "missing_dependency" }

      it { is_expected.to be >= Gem::Version.new("0.2.10") }
    end

    context "with a binary specified" do
      let(:manifest_fixture_name) { "binary" }
      let(:lockfile_fixture_name) { "bare_version_specified" }

      it { is_expected.to be >= Gem::Version.new("0.2.10") }
    end

    context "with a default-run specified" do
      let(:manifest_fixture_name) { "default_run" }
      let(:lockfile_fixture_name) { "bare_version_specified" }

      it { is_expected.to be >= Gem::Version.new("0.2.10") }
    end

    context "with a target-specific dependency" do
      let(:manifest_fixture_name) { "target_dependency" }
      let(:lockfile_fixture_name) { "target_dependency" }
      let(:dependency_name) { "time" }
      let(:dependency_version) { "0.1.12" }
      let(:string_req) { "<=0.1.12" }

      it { is_expected.to be >= Gem::Version.new("0.1.41") }
    end

    context "with a linked dependency" do
      let(:manifest_fixture_name) { "linked_dependency" }

      it { is_expected.to be >= Gem::Version.new("0.2.10") }
    end

    context "with a missing version (for another dependency)" do
      let(:manifest_fixture_name) { "missing_version" }
      let(:lockfile_fixture_name) { "missing_version" }

      let(:dependency_name) { "time" }
      let(:dependency_version) { "0.1.38" }
      let(:string_req) { "0.1.12" }

      it "raises a helpful error" do
        expect { resolver.latest_resolvable_version }
          .to raise_error do |error|
            expect(error).to be_a(Dependabot::DependencyFileNotResolvable)
            expect(error.message)
              .to include("version for the requirement `regex = \"^99.0.0\"`")
          end
      end

      context "without a lockfile" do
        let(:unprepared_dependency_files) { [manifest] }

        it "raises a helpful error" do
          expect { resolver.latest_resolvable_version }
            .to raise_error do |error|
              expect(error).to be_a(Dependabot::DependencyFileNotResolvable)
              expect(error.message)
                .to include("version for the requirement `regex = \"^99.0.0\"`")
            end
        end
      end
    end

    context "with a missing rust-toolchain file" do
      let(:manifest_fixture_name) { "requires_nightly" }
      let(:lockfile_fixture_name) { "bare_version_specified" }

      it "raises a DependencyFileNotResolvable error" do
        expect { latest_resolvable_version }
          .to raise_error(Dependabot::DependencyFileNotResolvable) do |error|
            # Test that the temporary path isn't included in the error message
            expect(error.message).not_to include("dependabot_20")
            expect(error.message).to include("requires a nightly version")
          end
      end
    end

    context "when using a toolchain that is too old" do
      let(:toolchain_file) do
        Dependabot::DependencyFile.new(
          name: "rust-toolchain",
          content: "[toolchain]\nchannel = \"1.67\"\n"
        )
      end
      let(:unprepared_dependency_files) { [manifest, lockfile, toolchain_file] }

      it "raises a helpful error" do
        expect { latest_resolvable_version }
          .to raise_error(Dependabot::DependencyFileNotEvaluatable)
      end
    end

    context "when using a feature that is not enabled" do
      let(:manifest_fixture_name) { "disabled_feature" }
      let(:lockfile_fixture_name) { "bare_version_specified" }

      it "raises a DependencyFileNotResolvable error" do
        expect { latest_resolvable_version }
          .to raise_error(Dependabot::DependencyFileNotResolvable) do |error|
            # Test that the temporary path isn't included in the error message
            expect(error.message).not_to include("dependabot_20")
            expect(error.message)
              .to include("feature `metabuild` is required")
          end
      end
    end

    context "when using a feature that doesn't exist on the dependency" do
      it "doesn't raise an error for singular feature mismatch" do
        error_message = "package `hashbrown` does not have that feature.\n" \
                        " package `hashbrown` does have feature `rayon`"
        error = Dependabot::SharedHelpers::HelperSubprocessFailed.new(
          message: error_message,
          error_context: {}
        )

        expect { resolver.send(:handle_cargo_errors, error) }.not_to raise_error
      end

      it "doesn't raise an error for plural feature mismatch" do
        error_message = "package `example` does not have these features"
        error = Dependabot::SharedHelpers::HelperSubprocessFailed.new(
          message: error_message,
          error_context: {}
        )

        expect { resolver.send(:handle_cargo_errors, error) }.not_to raise_error
      end
    end

    context "with a dependency that doesn't exist" do
      let(:unprepared_dependency_files) { [manifest] }
      let(:manifest_fixture_name) { "non_existent_package" }

      let(:dependency_name) { "no_exist_bad_time" }
      let(:dependency_version) { nil }
      let(:string_req) { "0.1.12" }

      it "raises a DependencyFileNotResolvable error" do
        expect { latest_resolvable_version }
          .to raise_error(Dependabot::DependencyFileNotResolvable) do |error|
            # Test that the temporary path isn't included in the error message
            expect(error.message).not_to include("dependabot_20")
            expect(error.message)
              .to include("no matching package named `no_exist_bad_time` found")
          end
      end

      context "when it isn't the package being updated" do
        let(:dependency_name) { "regex" }
        let(:string_req) { "0.1.41" }

        it "raises a DependencyFileNotResolvable error" do
          expect { latest_resolvable_version }
            .to raise_error(Dependabot::DependencyFileNotResolvable) do |error|
              # Test that the temporary path isn't included in the error message
              expect(error.message).not_to include("dependabot_20")
              expect(error.message)
                .to include("no matching package named `no_exist_bad_time`")
            end
        end
      end

      context "with some TOML that Cargo can't parse" do
        let(:manifest_fixture_name) { "bad_name" }
        let(:lockfile_fixture_name) { "bad_name" }

        it "raises a DependencyFileNotResolvable error" do
          expect { latest_resolvable_version }
            .to raise_error(Dependabot::DependencyFileNotResolvable) do |error|
              # Test that the temporary path isn't included in the error message
              expect(error.message).not_to include("dependabot_20")
              expect(error.message.downcase)
                .to include("invalid character `;` in package name")
            end
        end
      end
    end

    context "with a blank requirement string" do
      let(:manifest_fixture_name) { "blank_version" }
      let(:lockfile_fixture_name) { "blank_version" }
      let(:string_req) { nil }

      it "raises a DependencyFileNotResolvable error" do
        expect { latest_resolvable_version }.to raise_error(Dependabot::DependencyFileNotResolvable) do |error|
          expect(error.message).to include("unexpected end of input while parsing major version")
        end
      end
    end

    context "with an optional dependency" do
      let(:manifest_fixture_name) { "optional_dependency" }
      let(:lockfile_fixture_name) { "optional_dependency" }
      let(:dependency_name) { "utf8-ranges" }
      let(:dependency_version) { "0.1.3" }
      let(:string_req) { "0.1.3" }

      it { is_expected.to eq(Gem::Version.new("1.0.5")) }
    end

    context "with a git dependency" do
      let(:manifest_fixture_name) { "git_dependency" }
      let(:lockfile_fixture_name) { "git_dependency" }
      let(:dependency_name) { "utf8-ranges" }
      let(:dependency_version) { "83141b376b93484341c68fbca3ca110ae5cd2708" }
      let(:string_req) { nil }
      let(:source) do
        {
          type: "git",
          url: "https://github.com/BurntSushi/utf8-ranges",
          branch: nil,
          ref: nil
        }
      end

      it { is_expected.to eq("be9b8dfcaf449453cbf83ac85260ee80323f4f77") }

      context "with a tag" do
        let(:manifest_fixture_name) { "git_dependency_with_tag" }
        let(:lockfile_fixture_name) { "git_dependency_with_tag" }
        let(:dependency_version) { "d5094c7e9456f2965dec20de671094a98c6929c2" }
        let(:source) do
          {
            type: "git",
            url: "https://github.com/BurntSushi/utf8-ranges",
            branch: nil,
            ref: "0.1.3"
          }
        end

        it { is_expected.to eq(dependency_version) }
      end

      context "when it is unreachable" do
        let(:manifest_fixture_name) { "git_dependency_unreachable" }
        let(:lockfile_fixture_name) { "git_dependency_unreachable" }
        let(:git_url) do
          "https://github.com/greysteil/utf8-ranges.git/info/" \
            "refs?service=git-upload-pack"
        end
        let(:auth_header) { "Basic eC1hY2Nlc3MtdG9rZW46dG9rZW4=" }

        before do
          stub_request(:get, git_url)
            .with(headers: { "Authorization" => auth_header })
            .to_return(status: 403)
        end

        it "raises a GitDependenciesNotReachable error" do
          expect { latest_resolvable_version }
            .to raise_error(Dependabot::GitDependenciesNotReachable) do |error|
              expect(error.dependency_urls)
                .to eq(["https://github.com/greysteil/utf8-ranges"])
            end
        end

        context "when skipped by the parser due to multiple URLs)" do
          let(:unprepared_dependency_files) do
            [manifest, workspace_child, workspace_child2]
          end
          let(:manifest_fixture_name) { "workspace_root_multiple" }
          let(:workspace_child) do
            Dependabot::DependencyFile.new(
              name: "lib/sub_crate/Cargo.toml",
              content: fixture("manifests", "workspace_child_with_git")
            )
          end
          let(:workspace_child2) do
            Dependabot::DependencyFile.new(
              name: "lib/sub_crate2/Cargo.toml",
              content:
                fixture("manifests", "workspace_child_with_git_unreachable")
            )
          end

          it "raises a GitDependenciesNotReachable error" do
            expect { latest_resolvable_version }
              .to raise_error(Dependabot::GitDependenciesNotReachable) do |error|
                expect(error.dependency_urls)
                  .to eq(["https://github.com/greysteil/utf8-ranges"])
              end
          end
        end
      end

      context "with an unfetchable locked ref for an unrelated git dep" do
        let(:manifest_fixture_name) { "git_dependency" }
        let(:lockfile_fixture_name) { "git_dependency_unfetchable_ref" }
        let(:requirements) do
          [{
            file: "Cargo.toml",
            requirement: string_req,
            groups: [],
            source: source
          }]
        end
        let(:dependency_name) { "time" }
        let(:dependency_version) { "0.1.39" }
        let(:string_req) { "0.1.12" }
        let(:source) { nil }

        it "raises a GitDependencyReferenceNotFound error" do
          expect { latest_resolvable_version }
            .to raise_error(Dependabot::GitDependencyReferenceNotFound) do |err|
              expect(err.dependency)
                .to eq("https://github.com/BurntSushi/utf8-ranges")
            end
        end
      end

      context "with an unreachable branch" do
        let(:manifest_fixture_name) { "git_dependency_with_unreachable_branch" }
        let(:lockfile_fixture_name) { "git_dependency_with_unreachable_branch" }
        let(:dependency_version) { "d5094c7e9456f2965dec20de671094a98c6929c2" }
        let(:source) do
          {
            type: "git",
            url: "https://github.com/BurntSushi/utf8-ranges",
            branch: "no_exist",
            ref: nil
          }
        end

        it "raises a GitDependencyReferenceNotFound error" do
          expect { latest_resolvable_version }
            .to raise_error(Dependabot::GitDependencyReferenceNotFound) do |err|
              expect(err.dependency)
                .to eq("https://github.com/BurntSushi/utf8-ranges")
            end
        end
      end
    end

    context "with a feature dependency, when the feature has been removed" do
      let(:manifest_fixture_name) { "feature_removed" }
      let(:lockfile_fixture_name) { "feature_removed" }
      let(:dependency_name) { "syntect" }
      let(:dependency_version) { "1.8.1" }
      let(:string_req) { "1.8" }

      it { is_expected.to eq(Gem::Version.new("1.8.1")) }
    end

    context "with multiple versions available of the dependency" do
      let(:manifest_fixture_name) { "multiple_versions" }
      let(:lockfile_fixture_name) { "multiple_versions" }
      let(:dependency_name) { "rand" }
      let(:dependency_version) { "0.4.1" }
      let(:string_req) { "0.4" }

      it { is_expected.to be >= Gem::Version.new("0.5.1") }

      context "when the dependency isn't top-level" do
        let(:manifest_fixture_name) { "multiple_versions_subdependency" }
        let(:lockfile_fixture_name) { "multiple_versions_subdependency" }
        let(:dependency_name) { "hyper" }
        let(:dependency_version) { "0.10.13" }
        let(:requirements) { [] }

        it { is_expected.to eq(Gem::Version.new("0.10.16")) }
      end
    end

    context "with multiple locked versions of a transitive dependency" do
      let(:manifest_fixture_name) { "multiple_locked_versions" }
      let(:lockfile_fixture_name) { "multiple_locked_versions" }
      let(:dependency_name) { "getrandom" }
      let(:dependency_version) { "0.4.2" }
      let(:requirements) { [] }

      it "returns the version of the exact package Cargo updated" do
        expect(latest_resolvable_version).to be >= Gem::Version.new("0.4.3")
        expect(latest_resolvable_version).to be < Gem::Version.new("0.5.0")
      end

      context "when resolving the older locked line" do
        let(:dependency_version) { "0.2.17" }

        it "does not report the newer line as its update" do
          expect(latest_resolvable_version).to be >= Gem::Version.new("0.2.17")
          expect(latest_resolvable_version).to be < Gem::Version.new("0.3.0")
        end
      end
    end

    context "when Cargo splits a unified line across a version boundary" do
      let(:manifest_fixture_name) { "split_locked_version" }
      let(:lockfile_fixture_name) { "split_locked_version" }
      let(:dependency_name) { "getrandom" }
      let(:dependency_version) { "0.3.4" }
      let(:requirements) { [] }
      let(:new_entry) do
        <<~ENTRY
          [[package]]
          name = "getrandom"
          version = "0.4.3"
          source = "registry+https://github.com/rust-lang/crates.io-index"
          checksum = "33dd44ee55ff66aa77bb88cc99dd00ee11ff22aa33bb44cc55dd66aa77bb88cc"

        ENTRY
      end

      before do
        status = instance_double(Process::Status, success?: true)
        allow(Open3).to receive(:capture2e) do
          content = File.read("Cargo.lock")
          File.write(
            "Cargo.lock",
            content.sub(
              %([[package]]\nname = "split-locked-version"),
              new_entry + %([[package]]\nname = "split-locked-version")
            )
          )
          ["", status]
        end
      end

      it "returns the newly introduced line rather than the retained one" do
        expect(latest_resolvable_version).to eq(Gem::Version.new("0.4.3"))
      end

      context "when the split adds more than one new identity" do
        let(:second_entry) do
          <<~ENTRY
            [[package]]
            name = "getrandom"
            version = "0.5.1"
            source = "registry+https://github.com/rust-lang/crates.io-index"
            checksum = "44ee55ff66aa77bb88cc99dd00ee11ff22aa33bb44cc55dd66aa77bb88cc99dd"

          ENTRY
        end

        before do
          status = instance_double(Process::Status, success?: true)
          allow(Open3).to receive(:capture2e) do
            content = File.read("Cargo.lock")
            File.write(
              "Cargo.lock",
              content.sub(
                %([[package]]\nname = "split-locked-version"),
                new_entry + second_entry + %([[package]]\nname = "split-locked-version")
              )
            )
            ["", status]
          end
        end

        it "returns the highest newly introduced line" do
          expect(latest_resolvable_version).to eq(Gem::Version.new("0.5.1"))
        end
      end
    end

    context "when a source-less package shares the git dependency's name" do
      let(:manifest_fixture_name) { "git_dependency_multiple_refs" }
      let(:lockfile_fixture_name) { "git_dependency_multiple_refs" }
      let(:dependency_name) { "utf8-ranges" }
      let(:dependency_version) { "83141b376b93484341c68fbca3ca110ae5cd2708" }
      let(:requirements) do
        [{
          file: "Cargo.toml",
          requirement: nil,
          groups: ["dependencies"],
          source: {
            type: "git",
            url: "https://github.com/BurntSushi/utf8-ranges",
            branch: "main",
            ref: nil
          }
        }]
      end

      before do
        status = instance_double(Process::Status, success?: true)
        allow(Open3).to receive(:capture2e).and_return(["", status])
      end

      it "ignores the source-less package when building the update spec" do
        expect(latest_resolvable_version.to_s)
          .to eq("83141b376b93484341c68fbca3ca110ae5cd2708")
      end
    end

    context "when there's a virtual workspace" do
      let(:manifest_fixture_name) { "virtual_workspace_root" }
      let(:lockfile_fixture_name) { "virtual_workspace" }
      let(:unprepared_dependency_files) do
        [manifest, lockfile, workspace_child]
      end
      let(:workspace_child) do
        Dependabot::DependencyFile.new(
          name: "src/sub_crate/Cargo.toml",
          content: fixture("manifests", "workspace_child")
        )
      end

      let(:dependency_name) { "log" }
      let(:dependency_version) { "0.4.0" }
      let(:string_req) { "2.0" }
      let(:requirements) do
        [{
          requirement: "=0.4.0",
          file: "src/sub_crate/Cargo.toml",
          groups: ["dependencies"],
          source: nil
        }]
      end

      it { is_expected.to be >= Gem::Version.new("0.4.4") }
    end

    context "when there is a workspace" do
      let(:unprepared_dependency_files) do
        [manifest, lockfile, workspace_child]
      end
      let(:manifest_fixture_name) { "workspace_root" }
      let(:lockfile_fixture_name) { "workspace" }
      let(:workspace_child) do
        Dependabot::DependencyFile.new(
          name: "lib/sub_crate/Cargo.toml",
          content: fixture("manifests", "workspace_child")
        )
      end
      let(:dependency_name) { "log" }
      let(:dependency_version) { "0.4.0" }
      let(:string_req) { "2.0" }
      let(:requirements) do
        [{
          requirement: "=0.4.0",
          file: "lib/sub_crate/Cargo.toml",
          groups: ["dependencies"],
          source: nil
        }]
      end

      it { is_expected.to be >= Gem::Version.new("0.4.4") }

      context "when Dependabot has been asked to run on only a child" do
        let(:unprepared_dependency_files) { [manifest, workspace_child] }
        let(:manifest) do
          Dependabot::DependencyFile.new(
            name: "../../Cargo.toml",
            directory: "lib/sub_crate/",
            content: fixture("manifests", "workspace_root")
          )
        end
        let(:workspace_child) do
          Dependabot::DependencyFile.new(
            name: "Cargo.toml",
            directory: "lib/sub_crate/",
            content: fixture("manifests", "workspace_child")
          )
        end
        let(:requirements) do
          [{
            requirement: "=0.4.0",
            file: "Cargo.toml",
            groups: ["dependencies"],
            source: nil
          }]
        end

        it "raises a DependencyFileNotResolvable error" do
          expect { latest_resolvable_version }
            .to raise_error(Dependabot::DependencyFileNotResolvable) do |error|
              # Test that the right details are included
              expect(error.message).to include("part of a Rust workspace")
            end
        end
      end

      context "when it is not correctly set up" do
        let(:unprepared_dependency_files) do
          [manifest, workspace_child]
        end
        let(:manifest_fixture_name) { "workspace_root" }
        let(:workspace_child) do
          Dependabot::DependencyFile.new(
            name: "Cargo.toml",
            content: fixture("manifests", "workspace_child"),
            directory: "/lib/sub_crate"
          )
        end
        let(:manifest) do
          Dependabot::DependencyFile.new(
            name: "../../Cargo.toml",
            content: fixture("manifests", "default_run"),
            directory: "/lib/sub_crate"
          )
        end

        it "raises a DependencyFileNotResolvable error" do
          expect { latest_resolvable_version }
            .to raise_error(Dependabot::DependencyFileNotResolvable) do |error|
              # Test that the temporary path isn't included in the error message
              expect(error.message).not_to include("dependabot_20")

              # Test that the right details are included
              expect(error.message).to include("wasn't a root")
            end
        end
      end
    end

    context "when not unlocking" do
      let(:dependency_files) { unprepared_dependency_files }

      it { is_expected.to eq(Gem::Version.new("0.1.80")) }
    end

    context "when multiple packages have a version conflict with one another" do
      let(:dependency_name) { "ructe" }
      let(:dependency_version) { "0b8acfe5eea15713bc56c156f974fa05967d0353" }
      let(:string_req) { nil }
      let(:source) { { type: "git", url: "https://github.com/kaj/ructe" } }
      let(:dependency_files) { project_dependency_files("version_conflict") }
      let(:unprepared_dependency_files) { project_dependency_files("version_conflict") }

      specify { expect(latest_resolvable_version).to be_nil }
    end

    context "with an optional dependency" do
      let(:manifest_fixture_name) { "bare_version_specified_as_optional" }
      let(:unprepared_dependency_files) { [manifest] }

      it { is_expected.to be >= Gem::Version.new("0.2.10") }
    end

    context "when attempting to resolve a subdependency of a path dependency" do
      let(:path_dependency_manifest) do
        Dependabot::DependencyFile.new(
          name: "src/s3/Cargo.toml",
          content: fixture("manifests", path_dependency_manifest_fixture_name)
        )
      end

      let(:manifest_fixture_name) { "path_dependency" }
      let(:path_dependency_manifest_fixture_name) { "cargo-registry-s3" }

      let(:unprepared_dependency_files) { [manifest, path_dependency_manifest] }

      let(:dependency_name) { "openssl" }
      let(:dependency_version) { "0.10" }
      let(:string_req) { "0.10" }

      it { is_expected.to be >= Gem::Version.new("0.10.41") }

      context "when the subdependency is optional" do
        let(:path_dependency_manifest_fixture_name) { "cargo-registry-s3-ssl-optional" }

        it { is_expected.to be_nil }
      end

      context "when the subdependency is optional but enabled by the parent" do
        let(:manifest_fixture_name) { "path_dependency_feature_enabled" }
        let(:path_dependency_manifest_fixture_name) { "cargo-registry-s3-ssl-optional" }

        it { is_expected.to be >= Gem::Version.new("0.10.41") }
      end
    end

    describe "#resolvability_error?" do
      context "with binary path errors" do
        it "detects couldn't find binary file error" do
          message = "couldn't find `src/chargebee_codegen.rs`. " \
                    "Please specify bin.path if you want to use a non-default path."
          expect(resolver.send(:resolvability_error?, message)).to be(true)
        end

        it "detects failed to find binary file error" do
          message = "failed to find `src/chargebee_codegen.rs` in package `my-package`"
          expect(resolver.send(:resolvability_error?, message)).to be(true)
        end

        it "detects could not find binary file error" do
          message = "could not find `src/main.rs` for binary `my-binary`"
          expect(resolver.send(:resolvability_error?, message)).to be(true)
        end

        it "detects cannot find binary error" do
          message = "cannot find binary `my_binary` in package `my_package`"
          expect(resolver.send(:resolvability_error?, message)).to be(true)
        end

        it "detects binary target not found error" do
          message = "binary target `my_target` not found in manifest"
          expect(resolver.send(:resolvability_error?, message)).to be(true)
        end

        it "detects bin.path hint message" do
          message = "error: cannot find binary file. Please specify bin.path if you want to use a non-default path."
          expect(resolver.send(:resolvability_error?, message)).to be(true)
        end
      end

      context "with existing error patterns" do
        it "detects failed to parse lock error" do
          message = "failed to parse lock file"
          expect(resolver.send(:resolvability_error?, message)).to be(true)
        end

        it "detects workspace error" do
          message = "believes it's in a workspace"
          expect(resolver.send(:resolvability_error?, message)).to be(true)
        end

        it "detects feature requirement error" do
          message = "feature `metabuild` is required"
          expect(resolver.send(:resolvability_error?, message)).to be(true)
        end
      end

      context "with non-resolvability errors" do
        context "with non-resolvability errors" do
          it "does not detect unrelated errors when original requirements are resolvable" do
            # Create a new resolver instance to avoid stubbing the subject
            non_error_resolver = described_class.new(
              dependency: dependency,
              prepared_dependency_files: dependency_files,
              original_dependency_files: unprepared_dependency_files,
              credentials: credentials
            )

            # Mock the original_requirements_resolvable? on the new instance
            allow(non_error_resolver).to receive(:original_requirements_resolvable?).and_return(true)

            message = "some other random error message"
            expect(non_error_resolver.send(:resolvability_error?, message)).to be(false)
          end
        end
      end
    end
  end

  describe "#precise_update_applies?" do
    let(:dependency_name) { "widget" }
    let(:dependency_version) { "2.0.119" }
    let(:requirements) { [] }
    let(:locked_source) { "registry+https://github.com/rust-lang/crates.io-index" }
    let(:candidate) { Dependabot::Cargo::Version.new("3.0.0") }
    let(:original_lockfile) do
      <<~TOML
        version = 4

        [[package]]
        name = "first-consumer"
        version = "1.0.0"
        dependencies = ["widget 2.0.119"]

        [[package]]
        name = "second-consumer"
        version = "1.0.0"
        dependencies = ["widget 3.0.0"]

        [[package]]
        name = "third-consumer"
        version = "1.0.0"
        dependencies = ["unrelated", "widget 2.0.119"]

        [[package]]
        name = "unrelated"
        version = "1.2.3"
        source = "#{locked_source}"

        [[package]]
        name = "widget"
        version = "2.0.119"
        source = "#{locked_source}"

        [[package]]
        name = "widget"
        version = "3.0.0"
        source = "#{locked_source}"
      TOML
    end
    let(:lockfile) { Dependabot::DependencyFile.new(name: "Cargo.lock", content: original_lockfile) }
    let(:applied_lockfile) do
      original_lockfile.sub('dependencies = ["widget 2.0.119"]', 'dependencies = ["widget 3.0.0"]')
    end

    it "accepts a consumer moving to an already locked version and starts each probe from the original lockfile" do
      before_each_attempt = []
      allow(TomlRB).to receive(:parse).and_call_original
      allow(Open3).to receive(:capture2e) do
        before_each_attempt << File.read("Cargo.lock")
        File.write("Cargo.lock", applied_lockfile)
        ["", instance_double(Process::Status, success?: true)]
      end

      expect(resolver.precise_update_applies?(candidate: candidate)).to be(true)
      expect(resolver.precise_update_applies?(candidate: Dependabot::Cargo::Version.new("2.0.121"))).to be(false)
      expect(before_each_attempt).to eq([original_lockfile, original_lockfile])
      expect(TomlRB).to have_received(:parse).with(original_lockfile).once
      expect(Open3).to have_received(:capture2e)
        .with(anything, "cargo update -p widget:2.0.119 --precise 3.0.0").once
    end

    it "rejects a successful command when only the other consumer references the candidate" do
      allow(Open3).to receive(:capture2e).and_return(["", instance_double(Process::Status, success?: true)])
      allow(TomlRB).to receive(:parse).and_call_original

      expect(resolver.precise_update_applies?(candidate: Dependabot::Cargo::Version.new("2.0.121"))).to be(false)
      expect(resolver.precise_update_applies?(candidate: candidate)).to be(false)
      expect(TomlRB).to have_received(:parse).with(original_lockfile).once
    end

    it "rejects a successful command that changes only an unrelated package" do
      allow(Open3).to receive(:capture2e) do
        File.write("Cargo.lock", original_lockfile.sub("1.2.3", "1.2.4"))
        ["", instance_double(Process::Status, success?: true)]
      end

      expect(resolver.precise_update_applies?(candidate: candidate)).to be(false)
    end

    context "with a virtual workspace" do
      let(:manifest_fixture_name) { "virtual_workspace_root" }
      let(:unprepared_dependency_files) do
        super() + [
          Dependabot::DependencyFile.new(name: "src/app/Cargo.toml", content: fixture("manifests", "default_run"))
        ]
      end

      it "sanitizes each prepared manifest once but writes fresh files for every probe" do
        manifests = dependency_files.select { |file| file.name.end_with?("Cargo.toml") }
        allow(TomlRB).to receive(:parse).and_call_original
        allow(Open3).to receive(:capture2e) do
          expect(File.read("Cargo.toml")).to include("[workspace]")
          child = File.read("src/app/Cargo.toml")
          expect(child).to include("[package]")
          expect(child).not_to include("default-run")
          # Simulate Cargo modifying a manifest to verify that the next probe starts from fresh files.
          File.write("src/app/Cargo.toml", "changed by the previous probe")
          ["", instance_double(Process::Status, success?: true)]
        end

        resolve_normally
        resolver.precise_update_applies?(candidate:)
        resolver.precise_update_applies?(candidate: Dependabot::Cargo::Version.new("2.0.121"))

        expect(Open3).to have_received(:capture2e).with(anything, /--precise /).twice
        manifests.each { |file| expect(TomlRB).to have_received(:parse).with(file.content).once }
      end
    end

    context "when the prepared manifests rewrite a Git consumer from SSH to HTTPS" do
      let(:git_revision) { "a" * 40 }
      let(:ssh_source) { "git+ssh://git@Git.Example.COM/Consumer?branch=stable##{git_revision}" }
      let(:https_source) { "git+https://git.example.com/Consumer?branch=stable##{git_revision}" }
      let(:manifest) do
        Dependabot::DependencyFile.new(name: "Cargo.toml", content: <<~TOML)
          [package]
          name = "project"
          version = "1.0.0"

          [dependencies]
          first-consumer = { git = "ssh://git@Git.Example.COM/Consumer", branch = "stable" }
        TOML
      end
      let(:original_lockfile) do
        super().sub(
          %(name = "first-consumer"\nversion = "1.0.0"\n),
          %(name = "first-consumer"\nversion = "1.0.0"\nsource = "#{ssh_source}"\n)
        )
      end
      let(:updated_lockfile) { applied_lockfile.sub(ssh_source, https_source) }

      before do
        allow(Open3).to receive(:capture2e) do
          File.write("Cargo.lock", updated_lockfile)
          ["", instance_double(Process::Status, success?: true)]
        end
      end

      it "verifies the consumer's move when Cargo lowercases the HTTPS hostname" do
        expect(resolver.precise_update_applies?(candidate: candidate)).to be(true)
      end

      context "when the consumer's repository path also changes case" do
        let(:updated_lockfile) { super().sub("/Consumer?", "/consumer?") }

        it "does not infer a move across distinct repository paths" do
          expect(resolver.precise_update_applies?(candidate: candidate)).to be(false)
        end
      end

      context "when the consumer's Git revision also changes" do
        let(:updated_lockfile) { super().sub(git_revision, "b" * 40) }

        it "does not infer a move across distinct revisions" do
          expect(resolver.precise_update_applies?(candidate: candidate)).to be(false)
        end
      end

      context "when the two Git sources originally identify separate consumers" do
        let(:other_git_source) { https_source }
        let(:original_lockfile) do
          super().sub(
            %(name = "second-consumer"\nversion = "1.0.0"\n),
            %(name = "first-consumer"\nversion = "1.0.0"\nsource = "#{other_git_source}"\n)
          )
        end
        let(:updated_lockfile) do
          original_lockfile.sub(<<~TOML, "")
            [[package]]
            name = "first-consumer"
            version = "1.0.0"
            source = "#{ssh_source}"
            dependencies = ["widget 2.0.119"]
          TOML
        end

        it "does not count the other consumer's existing reference as an update" do
          expect(resolver.precise_update_applies?(candidate: candidate)).to be(false)
        end

        context "when both consumers use SSH with different hostname casing" do
          let(:other_git_source) { ssh_source.sub("Git.Example.COM", "git.example.com") }
          let(:updated_lockfile) { super().sub(other_git_source, https_source) }

          it "does not infer which consumer the HTTPS URL came from" do
            expect(resolver.precise_update_applies?(candidate: candidate)).to be(false)
          end
        end
      end
    end

    context "when two sources provide the same locked crate and version" do
      subject(:precise_update_applies) { resolver.precise_update_applies?(candidate: candidate) }

      let(:candidate) { Dependabot::Cargo::Version.new("2.0.120") }
      let(:other_source) { "sparse+https://registry.example.com/index/" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: dependency_version,
          requirements: requirements,
          package_manager: "cargo",
          metadata: { cargo_package_source: locked_source }
        )
      end
      let(:original_lockfile) do
        <<~TOML
          version = 4

          [[package]]
          name = "first-consumer"
          version = "1.0.0"
          dependencies = ["widget 2.0.119 (#{locked_source})"]

          [[package]]
          name = "second-consumer"
          version = "1.0.0"
          dependencies = ["widget 2.0.119 (#{other_source})"]

          [[package]]
          name = "widget"
          version = "2.0.119"
          source = "#{locked_source}"

          [[package]]
          name = "widget"
          version = "2.0.119"
          source = "#{other_source}"
        TOML
      end
      let(:updated_source) { locked_source }
      let(:updated_lockfile) do
        original_lockfile.sub("widget 2.0.119 (#{updated_source})", "widget 2.0.120").sub(
          %(version = "2.0.119"\nsource = "#{updated_source}"),
          %(version = "2.0.120"\nsource = "#{updated_source}")
        )
      end

      before do
        command = "cargo update -p #{locked_source}#widget@2.0.119 --precise 2.0.120"
        allow(Open3).to receive(:capture2e).with(anything, Dependabot::SharedHelpers.escape_command(command)) do
          File.write("Cargo.lock", updated_lockfile)
          ["", instance_double(Process::Status, success?: true)]
        end
      end

      it "qualifies the command by source and verifies the intended consumer's update" do
        expect(precise_update_applies).to be(true)
      end

      context "when only the other source's consumer moves" do
        let(:updated_source) { other_source }

        it "does not accept the transition from the other source" do
          expect(precise_update_applies).to be(false)
        end
      end
    end

    it "verifies a newly added target when Cargo leaves the sole consumer's reference unqualified" do
      before = <<~TOML
        version = 4

        [[package]]
        name = "consumer"
        version = "1.0.0"
        dependencies = ["widget"]

        [[package]]
        name = "widget"
        version = "2.0.119"
        source = "#{locked_source}"
      TOML
      lockfile.content = before
      allow(Open3).to receive(:capture2e) do
        File.write("Cargo.lock", before.sub('"2.0.119"', '"3.0.0"'))
        ["", instance_double(Process::Status, success?: true)]
      end

      expect(resolver.precise_update_applies?(candidate: candidate)).to be(true)
    end

    it "skips a resolver conflict caused by the exact candidate" do
      message = <<~ERROR
        error: failed to select a version for `helper`.
            ... required by package `widget v3.0.0`
        versions that meet the requirements `^1.1.0` are: 1.1.0

        all possible versions conflict with previously selected packages
      ERROR
      allow(Open3).to receive(:capture2e).and_return([message, instance_double(Process::Status, success?: false)])

      expect(resolver.precise_update_applies?(candidate: candidate)).to be(false)
    end

    it "skips a missing indirect dependency required by the exact candidate" do
      headings = [
        "error: no matching package named `missing` found",
        "error: no matching package found\nsearched package name: `missing`"
      ]
      headings.each do |heading|
        message = <<~ERROR
          #{heading}
          location searched: crates.io index
          required by package `helper v1.0.0`
              ... which satisfies dependency `helper = "^1"` of package `widget v3.0.0`
              ... which satisfies dependency `widget = ">=2.0.119"` of package `consumer v0.1.0`
        ERROR
        allow(Open3).to receive(:capture2e).and_return([message, instance_double(Process::Status, success?: false)])

        expect(resolver.precise_update_applies?(candidate: candidate)).to be(false)
      end
    end

    context "when Cargo reports a dependency cycle" do
      let(:cycle_version) { "3.0.0" }
      let(:message) do
        <<~ERROR
          error: cyclic package dependency: package `widget v#{cycle_version}` depends on itself. Cycle:
          package `widget v#{cycle_version}`
              ... which satisfies dependency `widget = ">=2"` of package `consumer v1.0.0`
              ... which satisfies dependency `consumer = "^1"` of package `widget v#{cycle_version}`
        ERROR
      end

      before do
        allow(Open3).to receive(:capture2e).and_return([message, instance_double(Process::Status, success?: false)])
      end

      it "skips the candidate when it participates in the cycle" do
        expect(resolver.precise_update_applies?(candidate: candidate)).to be(false)
      end

      context "when the cycle involves a different version of the same crate" do
        let(:cycle_version) { "2.0.119" }

        it "surfaces the cycle as a resolution error" do
          expect { resolver.precise_update_applies?(candidate: candidate) }
            .to raise_error(Dependabot::DependencyFileNotResolvable, /cyclic package dependency/)
        end

        context "when the diagnostic ends before the cycle closes" do
          let(:message) { super().lines[0...-1].join }

          it "surfaces the incomplete cycle even after ordinary resolution succeeds" do
            resolve_normally

            expect { resolver.precise_update_applies?(candidate: candidate) }
              .to raise_error(Dependabot::DependencyFileNotResolvable, /cyclic package dependency/)
          end
        end
      end
    end

    def resolve_normally
      allow(Open3).to receive(:capture2e).with(anything, /widget:2\.0\.119 -vv$/) do
        File.write("Cargo.lock", original_lockfile.gsub("2.0.119", "4.0.0"))
        ["", instance_double(Process::Status, success?: true)]
      end
      expect(resolver.latest_resolvable_version.to_s).to eq("4.0.0")
    end

    def expect_indirect_candidate_failure(message)
      allow(Open3).to receive(:capture2e).and_return([message, instance_double(Process::Status, success?: false)])

      expect { resolver.precise_update_applies?(candidate: candidate) }
        .to raise_error(Dependabot::DependencyFileNotResolvable, /second-consumer/)

      resolve_normally

      expect(resolver.precise_update_applies?(candidate: candidate)).to be(false)
    end

    context "when Cargo omits the candidate from a native library conflict" do
      before do
        message = <<~ERROR
          error: failed to select a version for `linker`.
              ... required by package `first-consumer v1.0.0`
          package `linker` links to the native library `native`, but it conflicts with a previous package
          package `linker v1.0.0`
              ... required by package `second-consumer v1.0.0`
          failed to select a version for `linker` which could resolve this conflict
        ERROR
        allow(Open3).to receive(:capture2e).and_return([message, instance_double(Process::Status, success?: false)])
      end

      it "surfaces the conflict without a successful ordinary resolution" do
        expect { resolver.precise_update_applies?(candidate: candidate) }
          .to raise_error(Dependabot::DependencyFileNotResolvable, /native library/)
      end

      it "skips the candidate when ordinary resolution succeeded" do
        resolve_normally

        expect(resolver.precise_update_applies?(candidate: candidate)).to be(false)
      end

      context "when ordinary resolution started from a different lockfile" do
        let(:dependency_files) do
          [manifest, Dependabot::DependencyFile.new(name: "Cargo.lock", content: applied_lockfile)]
        end

        it "surfaces the conflict" do
          resolve_normally

          expect { resolver.precise_update_applies?(candidate: candidate) }
            .to raise_error(Dependabot::DependencyFileNotResolvable, /native library/)
        end
      end
    end

    it "skips an indirect cycle when only a different version of a participant was already locked" do
      resolve_normally
      message = <<~ERROR
        error: cyclic package dependency: package `helper v1.0.0` depends on itself. Cycle:
        package `helper v1.0.0`
            ... which satisfies dependency `helper = "^1"` of package `first-consumer v2.0.0`
            ... which satisfies dependency `first-consumer = "^2"` of package `helper v1.0.0`
      ERROR
      allow(Open3).to receive(:capture2e).and_return([message, instance_double(Process::Status, success?: false)])

      expect(resolver.precise_update_applies?(candidate: candidate)).to be(false)
    end

    it "skips a yanked requirement through an existing dependency only after ordinary resolution succeeds" do
      expect_indirect_candidate_failure(<<~ERROR)
        error: failed to select a version for the requirement `linker = "^2"`
          version 2.0.0 is yanked
        location searched: crates.io index
        required by package `second-consumer v1.0.0`
      ERROR
    end

    it "skips a version conflict through an existing dependency only after ordinary resolution succeeds" do
      expect_indirect_candidate_failure(<<~ERROR)
        error: failed to select a version for `pinned`.
            ... required by package `second-consumer v1.0.0`
        versions that meet the requirements `=1.0.1` are: 1.0.1

        all possible versions conflict with previously selected packages

          previously selected package `pinned v1.0.0`
            ... required by package `first-consumer v1.0.0`

        failed to select a version for `pinned` which could resolve this conflict
      ERROR
    end

    it "surfaces an incomplete conflict even after ordinary resolution succeeds" do
      resolve_normally
      message = <<~ERROR
        error: failed to select a version for `helper`.
            ... required by package `second-consumer v1.0.0`
        all possible versions conflict with previously selected packages
      ERROR
      allow(Open3).to receive(:capture2e).and_return([message, instance_double(Process::Status, success?: false)])

      expect { resolver.precise_update_applies?(candidate: candidate) }
        .to raise_error(Dependabot::DependencyFileNotResolvable, /second-consumer/)
    end

    it "surfaces registry access errors even when the candidate is in the dependency chain" do
      message = <<~ERROR
        error: failed to get `helper` as a dependency of package `widget v3.0.0`

        Caused by:
          failed to query replaced source registry `crates-io`

        Caused by:
          failed to get successful HTTP response from the registry, got 401
      ERROR
      allow(Open3).to receive(:capture2e).and_return([message, instance_double(Process::Status, success?: false)])

      expect { resolver.precise_update_applies?(candidate: candidate) }
        .to raise_error(Dependabot::DependencyFileNotResolvable, /got 401/)
    end
  end

  describe "#write_manifest_files" do
    let(:manifest_fixture_name) { "bare_version_specified" }
    let(:lockfile_fixture_name) { "bare_version_specified" }
    let!(:manifest_content) { fixture("manifests", "bare_version_specified") }
    let!(:lockfile_content) { fixture("lockfiles", "bare_version_specified") }

    context "when file names have absolute paths" do
      let(:absolute_path_manifest) do
        Dependabot::DependencyFile.new(
          name: "/Cargo.toml", # Absolute path that would cause permission error
          content: manifest_content
        )
      end
      let(:absolute_path_lockfile) do
        Dependabot::DependencyFile.new(
          name: "/Cargo.lock",
          content: lockfile_content
        )
      end
      let(:unprepared_dependency_files) { [absolute_path_manifest, absolute_path_lockfile] }

      it "converts absolute paths to relative paths to avoid permission errors" do
        # Create a temporary directory to test file writing
        Dir.mktmpdir do |temp_dir|
          Dir.chdir(temp_dir) do
            # This should not raise a permission error
            expect { resolver.send(:write_manifest_files, prepared: false) }.not_to raise_error

            # Verify that the files were written with relative paths
            expect(File.exist?("Cargo.toml")).to be(true)
            expect(File.read("Cargo.toml")).to include("[package]")
          end
        end
      end
    end

    context "when file names have relative paths" do
      let(:relative_path_manifest) do
        Dependabot::DependencyFile.new(
          name: "subdir/Cargo.toml",
          content: manifest_content
        )
      end
      let(:relative_path_lockfile) do
        Dependabot::DependencyFile.new(
          name: "subdir/Cargo.lock",
          content: lockfile_content
        )
      end
      let(:unprepared_dependency_files) { [relative_path_manifest, relative_path_lockfile] }

      it "preserves relative paths and creates necessary directories" do
        Dir.mktmpdir do |temp_dir|
          Dir.chdir(temp_dir) do
            expect { resolver.send(:write_manifest_files, prepared: false) }.not_to raise_error

            # Verify that the subdirectory was created and files were written
            expect(File.exist?("subdir/Cargo.toml")).to be(true)
            expect(File.read("subdir/Cargo.toml")).to include("[package]")
            expect(Dir.exist?("subdir/src")).to be(true)
            expect(File.exist?("subdir/src/lib.rs")).to be(true)
          end
        end
      end
    end

    context "when file names are just filenames without paths" do
      let(:simple_manifest) do
        Dependabot::DependencyFile.new(
          name: "Cargo.toml",
          content: manifest_content
        )
      end
      let(:simple_lockfile) do
        Dependabot::DependencyFile.new(
          name: "Cargo.lock",
          content: lockfile_content
        )
      end
      let(:unprepared_dependency_files) { [simple_manifest, simple_lockfile] }

      it "writes files in the current directory" do
        Dir.mktmpdir do |temp_dir|
          Dir.chdir(temp_dir) do
            expect { resolver.send(:write_manifest_files, prepared: false) }.not_to raise_error

            expect(File.exist?("Cargo.toml")).to be(true)
            expect(File.read("Cargo.toml")).to include("[package]")
            expect(Dir.exist?("src")).to be(true)
            expect(File.exist?("src/lib.rs")).to be(true)
          end
        end
      end
    end
  end
end
