# typed: false
# frozen_string_literal: true

# Sorbet cannot resolve child-context-only project_name fixtures or closures in generated examples.

require "spec_helper"
require "dependabot/npm_and_yarn/file_updater/pnpm_lockfile_updater"
require_relative "../../../support/node_runtime"
require "base64"
require "digest"
require "rubygems/package"
require "stringio"
require "webrick"
require "zlib"

RSpec.describe Dependabot::NpmAndYarn::FileUpdater::PnpmLockfileUpdater do
  subject(:updated_pnpm_lock_content) do
    updater.updated_pnpm_lock_content(pnpm_lock, updated_pnpm_workspace_content: workspace_files)
  end

  let(:workspace_files) { nil }
  let(:updater) do
    described_class.new(
      dependency_files: files,
      dependencies: dependencies,
      credentials: credentials,
      repo_contents_path: repo_contents_path
    )
  end
  let(:dependencies) { [dependency] }
  let(:credentials) do
    [Dependabot::Credential.new(
      {
        "type" => "git_source",
        "host" => "github.com"
      }
    )]
  end
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: version,
      previous_version: previous_version,
      requirements: requirements,
      previous_requirements: previous_requirements,
      package_manager: "npm_and_yarn"
    )
  end
  let(:dependency_name) { "fetch-factory" }
  let(:version) { "0.0.2" }
  let(:previous_version) { "0.0.1" }
  let(:requirements) do
    [{
      file: "package.json",
      requirement: "^0.0.2",
      groups: ["dependencies"],
      source: nil
    }]
  end
  let(:previous_requirements) do
    [{
      file: "package.json",
      requirement: "^0.0.1",
      groups: ["dependencies"],
      source: nil
    }]
  end

  let(:files) { project_dependency_files(project_name) }

  let(:pnpm_lock) do
    files.find { |f| f.name == "pnpm-lock.yaml" }
  end

  let(:tmp_path) { Dependabot::Utils::BUMP_TMP_DIR_PATH }

  let(:repo_contents_path) { build_tmp_repo(project_name, path: "projects") }

  before do
    FileUtils.mkdir_p(tmp_path)
    allow(Dependabot::Experiments).to receive(:enabled?)
      .with(:enable_audit_fix_fallback).and_return(true)
  end

  after do
    Dependabot::Experiments.reset!
  end

  describe "errors" do
    # pnpm 12 prints errors as a bordered, hard-wrapped block. These are real outputs, captured by running the
    # same fixtures through pnpm 12.10.1, and must be classified the way the pnpm 11 output is.
    context "with pnpm 12 error output" do
      {
        "private_tarball_urls" => Dependabot::PrivateSourceAuthenticationFailure,
        "private_registry_ghpr" => Dependabot::PrivateSourceAuthenticationFailure,
        "nonexistent_dependency_yanked_version" => Dependabot::PrivateSourceAuthenticationFailure,
        "private_package_access" => Dependabot::PrivateSourceAuthenticationFailure,
        "private_package_access_with_package_name" => Dependabot::PrivateSourceAuthenticationFailure,
        "private_repo_no_access" => Dependabot::PrivateSourceAuthenticationFailure,
        "private_repo_with_server_error" => Dependabot::PrivateSourceAuthenticationFailure,
        "nonexistent_locked_dependency" => Dependabot::PrivateSourceAuthenticationFailure,
        "private_registry_no_config" => Dependabot::DependencyNotFound,
        "private_dep_access_with_no_package_name" => Dependabot::DependencyNotFound,
        "missing_workspace_package" => Dependabot::DependencyFileNotResolvable,
        "missing_workspace_dir_package" => Dependabot::DependencyFileNotResolvable,
        "tarball_integrity" => Dependabot::DependencyFileNotResolvable
      }.each do |scenario, error_class|
        context "with #{scenario}" do
          let(:project_name) { "pnpm/#{scenario}" }

          before do
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
              Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                message: fixture("pnpm_errors", "pnpm12", "#{scenario}.txt"),
                error_context: {}
              )
            )
          end

          it "raises #{error_class}" do
            expect { updated_pnpm_lock_content }.to raise_error(error_class)
          end
        end
      end

      # Real output for failures that are not about one project's registry access, captured with pnpm 11.25.0 and
      # 12.10.1. pnpm 12 renamed the codes for a failed registry request and for metadata it cannot decode, and
      # reports an unparsable patch as INVALID_PATCH. A patch that does not apply is PATCH_FAILED on both.
      [
        %w(pnpm12 outdated_lockfile),
        %w(pnpm12 peer_dep_issues),
        %w(pnpm12 patch_invalid),
        %w(pnpm12 patch_failed),
        %w(pnpm11 patch_failed),
        %w(pnpm12 network_error),
        %w(pnpm11 network_error),
        %w(pnpm12 broken_metadata)
      ].each do |version_dir, scenario|
        context "with #{scenario} (#{version_dir} output)" do
          let(:project_name) { "pnpm/simple" }

          before do
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
              Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                message: fixture("pnpm_errors", version_dir, "#{scenario}.txt"),
                error_context: {}
              )
            )
          end

          it "raises DependencyFileNotResolvable" do
            expect { updated_pnpm_lock_content }.to raise_error(Dependabot::DependencyFileNotResolvable)
          end
        end
      end

      # A patch in patchedDependencies is keyed by the exact version it was made for ("pkg@1.0.0"), so updating a
      # patched package leaves its patch without a package. Real output, captured with pnpm 10.34.9, 11.28.9 and
      # 12.10.1.
      %w(pnpm10 pnpm11 pnpm12).each do |version_dir|
        context "with a patch that no package uses after the update (#{version_dir} output)" do
          let(:project_name) { "pnpm/simple" }

          before do
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
              Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                message: fixture("pnpm_errors", version_dir, "unused_patch.txt"),
                error_context: {}
              )
            )
          end

          it "raises DependencyFileNotResolvable naming the dependency and the patch" do
            expect { updated_pnpm_lock_content }.to raise_error(Dependabot::DependencyFileNotResolvable) do |error|
              expect(error.message).to include("\"#{dependency_name}\"", "is-odd@3.0.0", "patchedDependencies")
            end
          end
        end
      end

      context "with several unused patches, one of them for a scoped package" do
        let(:project_name) { "pnpm/simple" }

        before do
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
            Dependabot::SharedHelpers::HelperSubprocessFailed.new(
              message: "[ERR_PNPM_UNUSED_PATCH] The following patches were not used: @bbob/core@4.2.0, " \
                       "@bbob/plugin-helper@4.2.0, eslint-nibble@8.1.0\n\nEither remove them from " \
                       "\"patchedDependencies\" or update them to match packages in your dependencies.",
              error_context: {}
            )
          )
        end

        it "names every patch" do
          expect { updated_pnpm_lock_content }.to raise_error(Dependabot::DependencyFileNotResolvable) do |error|
            expect(error.message).to include("@bbob/core@4.2.0", "@bbob/plugin-helper@4.2.0", "eslint-nibble@8.1.0")
          end
        end
      end

      {
        "github:owner/repo#main" => "https://github.com/owner/repo",
        "owner/repo" => "https://github.com/owner/repo",
        "git+ssh://git@github.com/owner/repo.git#v1" => "https://github.com/owner/repo",
        "git+ssh://git@github.com:owner/repo.git" => "https://github.com/owner/repo",
        "ssh://git@gitlab.com:group/repo.git" => "https://gitlab.com/group/repo",
        "git@github.com:owner/repo.git" => "https://github.com/owner/repo",
        "git+https://github.com/owner/repo.git#semver:^1.0.0" => "https://github.com/owner/repo"
      }.each do |specifier, url|
        context "with the git dependency specifier #{specifier}" do
          let(:project_name) { "pnpm/simple" }

          before do
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
              Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                message: "[ERR_PNPM_GIT_RESOLVE_FAILED] Failed to resolve git dependency \"#{specifier}\": " \
                         "git ls-remote failed: fatal: could not read Username",
                error_context: {}
              )
            )
          end

          it "reports the repository URL #{url}" do
            expect { updated_pnpm_lock_content }.to raise_error(Dependabot::GitDependenciesNotReachable) do |error|
              expect(error.dependency_urls).to eq([url])
            end
          end
        end
      end

      %w(pnpm10 pnpm11 pnpm12).each do |version_dir|
        context "with a release-age window no version meets (#{version_dir} output)" do
          let(:project_name) { "pnpm/simple" }

          before do
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
              Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                message: fixture("pnpm_errors", version_dir, "no_mature_matching_version.txt"),
                error_context: {}
              )
            )
          end

          it "raises UpdateNotPossible naming the dependencies being updated when pnpm rejected another package" do
            expect { updated_pnpm_lock_content }.to raise_error(Dependabot::UpdateNotPossible) do |error|
              expect(error.dependencies).to eq([dependency_name])
            end
          end

          context "when the package pnpm rejected is one of several being updated" do
            let(:dependencies) do
              [
                dependency,
                Dependabot::Dependency.new(
                  name: "@types/node",
                  version: "24.19.1",
                  previous_version: "24.0.0",
                  requirements: requirements,
                  previous_requirements: previous_requirements,
                  package_manager: "npm_and_yarn"
                )
              ]
            end

            it "names only that one" do
              expect { updated_pnpm_lock_content }.to raise_error(Dependabot::UpdateNotPossible) do |error|
                expect(error.dependencies).to eq(["@types/node"])
              end
            end
          end
        end
      end

      context "with lockfile entries the repo's own release-age policy rejects (pnpm 11 output)" do
        let(:project_name) { "pnpm/simple" }

        before do
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
            Dependabot::SharedHelpers::HelperSubprocessFailed.new(
              message: fixture("pnpm_errors", "pnpm11", "release_age_violation.txt"),
              error_context: {}
            )
          )
        end

        it "is not reported as an update that is not possible, since it is not about the update" do
          expect { updated_pnpm_lock_content }.to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed)
        end
      end

      context "with an unrecognized pnpm-workspace.yaml setting" do
        let(:project_name) { "pnpm/simple" }

        before do
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
            Dependabot::SharedHelpers::HelperSubprocessFailed.new(
              message: fixture("pnpm_errors", "pnpm12", "unrecognized_workspace_settings.txt"),
              error_context: {}
            )
          )
        end

        it "raises DependencyFileNotResolvable naming the setting" do
          expect { updated_pnpm_lock_content }.to raise_error(
            Dependabot::DependencyFileNotResolvable,
            /pnpm-workspace\.yaml has "minimumReleaseAg" that this version of pnpm does not recognize/
          )
        end
      end

      {
        "pnpm12" => "https://github.com/dsp-testing/this-repo-does-not-exist-xyz",
        "pnpm11" => "https://github.com/dsp-testing/this-repo-does-not-exist-xyz"
      }.each do |version_dir, url|
        context "with a git dependency pnpm cannot reach (#{version_dir} output)" do
          let(:project_name) { "pnpm/simple" }

          before do
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
              Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                message: fixture("pnpm_errors", version_dir, "git_resolve_failed.txt"),
                error_context: {}
              )
            )
          end

          it "raises GitDependenciesNotReachable with the repository URL" do
            expect { updated_pnpm_lock_content }.to raise_error(Dependabot::GitDependenciesNotReachable) do |error|
              expect(error.dependency_urls).to eq([url])
            end
          end
        end
      end

      context "when the lockfile version is one pnpm 12 can't read" do
        let(:project_name) { "pnpm/simple" }

        before do
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
            Dependabot::SharedHelpers::HelperSubprocessFailed.new(
              message: fixture("pnpm_errors", "pnpm12", "old_lockfile_v6.txt"),
              error_context: {}
            )
          )
        end

        it "raises DependencyFileNotSupported naming both lockfile versions" do
          expect { updated_pnpm_lock_content }.to raise_error(
            Dependabot::DependencyFileNotSupported,
            /pnpm-lock\.yaml has lockfileVersion 6\.0, .* only supports lockfileVersion 9\.x/
          )
        end
      end
    end

    context "with a dependency version that can't be found" do
      let(:project_name) { "pnpm/yanked_version" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::DependencyFileNotResolvable)
      end
    end

    context "with an invalid requirement in the package.json" do
      let(:project_name) { "pnpm/invalid_requirement" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::DependencyFileNotResolvable)
      end
    end

    context "when there is a lockfile with tarball urls we don't have access to" do
      let(:project_name) { "pnpm/private_tarball_urls" }
      let(:dependency_name) { "@dsp-testing/inner-source-top-secret-npm-2" }
      let(:version) { "1.0.4" }
      let(:previous_version) { "1.0.3" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::PrivateSourceAuthenticationFailure)
      end
    end

    context "when there is a lockfile with tarball urls we don't have access to" do
      let(:project_name) { "pnpm/private_package_access" }
      let(:dependency_name) { "@private-pkg/inner-source-top-secret-npm-2" }
      let(:version) { "1.0.4" }
      let(:previous_version) { "1.0.3" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::PrivateSourceAuthenticationFailure)
      end
    end

    # Real pnpm output for repositories Dependabot cannot update. pnpm 10 prints the code between thin spaces,
    # pnpm 11 in brackets and pnpm 12 in a bordered block.
    context "with failures that need a change in the repository" do
      {
        %w(pnpm10 missing_tarball_integrity) => Dependabot::DependencyFileNotResolvable,
        %w(pnpm11 missing_tarball_integrity) => Dependabot::DependencyFileNotResolvable,
        %w(pnpm10 invalid_workspace_configuration) => Dependabot::DependencyFileNotResolvable,
        %w(pnpm12 bad_runtime_version) => Dependabot::ToolVersionNotSupported,
        %w(pnpm12 bad_runtime_version_exact) => Dependabot::ToolVersionNotSupported
      }.each do |(version_dir, scenario), error_class|
        context "with #{scenario} (#{version_dir} output)" do
          let(:project_name) { "pnpm/simple" }

          before do
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
              Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                message: fixture("pnpm_errors", version_dir, "#{scenario}.txt"),
                error_context: {}
              )
            )
          end

          it "raises #{error_class}" do
            expect { updated_pnpm_lock_content }.to raise_error(error_class)
          end
        end
      end
    end

    context "when package.json declares a supported Node.js engine" do
      include NodeRuntimeSpecHelper

      let(:dependency_name) { "runtime-test-package" }
      let(:version) { "1.0.1" }
      let(:previous_version) { "1.0.0" }
      let(:requirements) do
        [{
          file: "package.json",
          requirement: "1.0.1",
          groups: ["dependencies"],
          source: nil
        }]
      end

      let(:previous_requirements) do
        [{ file: "package.json", requirement: "1.0.0", groups: ["dependencies"], source: nil }]
      end
      let(:project_name) { "pnpm/node18_runtime" }

      before { stub_node_runtime(18) }

      it "updates the lockfile using the declared Node.js version" do
        registry = WEBrick::HTTPServer.new(
          BindAddress: "127.0.0.1", Port: 0, AccessLog: [], Logger: WEBrick::Log.new(File::NULL, 7)
        )
        url = "http://127.0.0.1:#{registry[:Port]}"
        requests = []
        archives = %w(1.0.0 1.0.1).to_h do |release|
          content = JSON.generate(name: dependency_name, version: release)
          tar = StringIO.new
          Gem::Package::TarWriter.new(tar) do |writer|
            writer.mkdir("package", 0o755)
            writer.add_file_simple("package/package.json", 0o644, content.bytesize) { |file| file.write(content) }
          end
          [release, Zlib.gzip(tar.string)]
        end
        registry.mount_proc "/runtime-test-package" do |request, response|
          requests << request.path
          if request.path.end_with?(".tgz")
            release = File.basename(request.path, ".tgz")
            response["Content-Type"] = "application/octet-stream"
            response.body = archives.fetch(release)
          else
            versions = archives.to_h do |release, archive|
              integrity = "sha512-#{Base64.strict_encode64(Digest::SHA512.digest(archive))}"
              [release, { name: dependency_name, version: release,
                          dist: { tarball: "#{url}/runtime-test-package/-/#{release}.tgz", integrity: integrity } }]
            end
            response["Content-Type"] = "application/json"
            response.body = JSON.generate(name: dependency_name, "dist-tags" => { latest: version }, versions: versions)
          end
        end
        registry_thread = Thread.new { registry.start }
        store = File.join(repo_contents_path, ".pnpm-store")
        allow(updater).to receive(:npmrc_content)
          .and_return("registry=#{url}\nengine-strict=true\nstore-dir=#{store}\n")

        lockfile = YAML.safe_load(updated_pnpm_lock_content)
        expect(lockfile.dig("dependencies", dependency_name, "version")).to eq(version)
        expect(requests).to include("/runtime-test-package", "/runtime-test-package/-/1.0.1.tgz")
        expect(Dependabot::NpmAndYarn::Helpers.node_version).to start_with("18.")
      ensure
        registry&.shutdown
        registry_thread&.join
      end
    end

    context "when package.json declares an unsupported npm engine" do
      let(:dependency_name) { "@npmcli/fs" }
      let(:version) { "3.1.1" }
      let(:previous_version) { "3.1.0" }
      let(:requirements) do
        [{
          file: "package.json",
          requirement: "3.1.1",
          groups: ["devDependencies"],
          source: nil
        }]
      end
      let(:previous_requirements) do
        [{
          file: "package.json",
          requirement: "3.1.0",
          groups: ["devDependencies"],
          source: nil
        }]
      end

      let(:project_name) { "pnpm/unsupported_engine_npm" }

      it "updates the dependency" do
        expect(updated_pnpm_lock_content).to include("@npmcli/fs@3.1.1")
      end
    end

    context "when there is a private registry we don't have access to" do
      let(:project_name) { "pnpm/private_package_access_with_package_name" }
      let(:dependency_name) { "@private-pkg/inner-source-top-secret-npm-2" }
      let(:version) { "1.0.4" }
      let(:previous_version) { "1.0.3" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::PrivateSourceAuthenticationFailure)
      end
    end

    context "when there is a private registry we don't have access to and no package name is mentioned" do
      let(:dependency_name) { "npm:rollup" }
      let(:version) { "2.80.0" }
      let(:previous_version) { "^2.79.1" }
      let(:requirements) do
        [{
          file: "package.json",
          requirement: "2.80.0",
          groups: ["devDependencies"],
          source: nil
        }]
      end
      let(:previous_requirements) do
        [{
          file: "package.json",
          requirement: "^2.79.1",
          groups: ["devDependencies"],
          source: nil
        }]
      end
      let(:project_name) { "pnpm/private_dep_access_with_no_package_name" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::DependencyNotFound)
      end
    end

    # pnpm 12 lists only the engines that failed, on one line (12.22) or wrapped after `wanted:` (12.18). A refused
    # engines.pnpm always fails, while engines.node fails only with engineStrict, so pnpm is reported when both are
    # listed.
    context "when pnpm 12 reports an unsupported engine" do
      let(:project_name) { "pnpm/simple" }
      let(:supported_pnpm) do
        Dependabot::NpmAndYarn::PNPMPackageManager::SUPPORTED_VERSIONS.map { |version| "#{version}.*" }.join(", ")
      end

      before { allow(Dependabot::NpmAndYarn::Helpers).to receive(:node_version).and_return("24.22.3") }

      {
        "unsupported_engine_node" => ["Node", ">=26.13.0 <27", "24.22.3"],
        "unsupported_engine_node_wrapped" => ["Node", ">=26.13.0 <27", "24.22.3"],
        "unsupported_engine_pnpm" => ["pnpm", "^10.26.0", :supported_pnpm],
        "unsupported_engine_node_and_pnpm" => ["pnpm", "use npm", :supported_pnpm],
        "unsupported_engine_node_and_pnpm_not_strict" => ["pnpm", "^10.26.0", :supported_pnpm],
        "unsupported_engine_escaped" => ["pnpm", 'use "npm" instead', :supported_pnpm],
        # A root warning (no engineStrict) comes before a workspace package's fatal pnpm mismatch
        "unsupported_engine_after_warning" => ["pnpm", "^10.26.0", :supported_pnpm],
        # pnpm prints the requirement with Rust's debug escapes, here a non-breaking space as `\u{a0}`
        "unsupported_engine_rust_escape" => ["pnpm", "^10.26.0\u00a0|| ^9", :supported_pnpm],
        # The workspace directory itself contains `: wanted: `
        "unsupported_engine_wanted_in_path" => ["pnpm", "^10.26.0", :supported_pnpm]
      }.each do |scenario, (tool_name, requirement, supported)|
        context "with #{scenario}" do
          before do
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
              Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                message: fixture("pnpm_errors", "pnpm12", "#{scenario}.txt"),
                error_context: {}
              )
            )
          end

          it "reports the #{tool_name} requirement" do
            expect { updated_pnpm_lock_content }.to raise_error(Dependabot::ToolVersionNotSupported) do |error|
              expect(error.tool_name).to eq(tool_name)
              expect(error.detected_version).to eq(requirement)
              expect(error.supported_versions).to eq(supported.is_a?(Symbol) ? public_send(supported) : supported)
            end
          end
        end
      end

      # A checkout in a temporary directory is redacted to `dependabot_tmp_dir` in the error message
      context "when the project is in a temporary directory" do
        before do
          tmp_path = "#{Dependabot::Utils::BUMP_TMP_DIR_PATH}/#{Dependabot::Utils::BUMP_TMP_FILE_PREFIX}abc123"
          message = fixture("pnpm_errors", "pnpm12", "unsupported_engine_pnpm.txt")
                    .gsub("/home/dependabot/dependabot-updater/repo", tmp_path)
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
            Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: message, error_context: {})
          )
        end

        it "reports the pnpm requirement" do
          expect { updated_pnpm_lock_content }.to raise_error(Dependabot::ToolVersionNotSupported) do |error|
            expect(error.tool_name).to eq("pnpm")
            expect(error.detected_version).to eq("^10.26.0")
          end
        end
      end

      # pnpm checks engines.node against a configured Node.js version instead of the one that runs
      context "when a nodeVersion setting is refused" do
        before do
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
            Dependabot::SharedHelpers::HelperSubprocessFailed.new(
              message: fixture("pnpm_errors", "pnpm12", "unsupported_engine_node_version_setting.txt"),
              error_context: {}
            )
          )
        end

        it "reports the conflicting settings" do
          expect { updated_pnpm_lock_content }.to raise_error(Dependabot::DependencyFileNotResolvable) do |error|
            expect(error.message).to include(
              "engines.node (>=22)", "Node.js 20.0.0", "the version the repository configures for pnpm", "24.22.3"
            )
          end
        end
      end

      # A dependency's engines field is not a requirement of the repository, so it is not reported as one
      context "when a dependency is refused" do
        before do
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
            Dependabot::SharedHelpers::HelperSubprocessFailed.new(
              message: fixture("pnpm_errors", "pnpm12", "unsupported_engine_dependency.txt"),
              error_context: {}
            )
          )
        end

        it "does not report a tool version of the repository" do
          expect { updated_pnpm_lock_content }.to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed)
        end
      end
    end

    # A repository pinned to pnpm 10 or 11 gets this error in the older layout, so the pnpm 11 output is replayed.
    context "when pnpm 11 reports an unsupported engine for pnpm" do
      let(:project_name) { "pnpm/unsupported_engine_pnpm" }

      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(
            message: fixture("pnpm_errors", "pnpm11", "unsupported_engine_pnpm.txt"),
            error_context: {}
          )
        )
      end

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::ToolVersionNotSupported)
      end
    end

    context "when pnpm 8 reports an unsupported engine with an old lockfile" do
      let(:project_name) { "pnpm/simple" }
      let(:error_fixture) { "unsupported_engine.txt" }
      let(:engines) { { "pnpm" => ">=9" } }
      let(:files) do
        super().map do |file|
          next file unless file.name == "package.json"

          file.dup.tap do |manifest|
            manifest.content = JSON.pretty_generate(
              JSON.parse(file.content).except("packageManager").merge("engines" => engines)
            )
          end
        end
      end

      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:pnpm_version)
          .and_return(Dependabot::NpmAndYarn::Version.new("8.15.9"))
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(
            message: fixture("pnpm_errors", "pnpm8", error_fixture),
            error_context: {}
          )
        )
      end

      it "explains the conflict between engines.pnpm and the lockfile" do
        expect { updated_pnpm_lock_content }.to raise_error(Dependabot::DependencyFileNotSupported) do |error|
          expect(error.message).to include(
            "package.json requires pnpm >=9 (engines.pnpm)",
            "#{pnpm_lock.path} is lockfileVersion 6.0",
            "Dependabot ran pnpm 8.15.9",
            "Regenerate the lockfile with a pnpm version that satisfies the requirement."
          )
        end
      end

      context "when only the Node engine is unsupported" do
        let(:error_fixture) { "unsupported_node_engine.txt" }
        let(:engines) { { "node" => ">=99" } }

        it "preserves the existing Node engine error" do
          expect { updated_pnpm_lock_content }.to raise_error(Dependabot::ToolVersionNotSupported) do |error|
            expect(error.tool_name).to eq("Node")
            expect(error.detected_version).to eq(">=99")
            expect(error.supported_versions).to eq("v24.21.0")
          end
        end
      end
    end

    context "with a dependency that can't be found" do
      let(:project_name) { "pnpm/nonexistent_dependency_yanked_version" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::PrivateSourceAuthenticationFailure)
      end
    end

    context "with a locked dependency that can't be found" do
      let(:dependency_name) { "@googleapis/youtube" }
      let(:version) { "13.0.0" }
      let(:previous_version) { "10.1.0" }
      let(:requirements) do
        [{
          file: "package.json",
          requirement: "^13.0.0",
          groups: ["dependencies"],
          source: nil
        }]
      end
      let(:previous_requirements) do
        [{
          file: "package.json",
          requirement: "^10.1.0",
          groups: ["dependencies"],
          source: nil
        }]
      end

      let(:project_name) { "pnpm/nonexistent_locked_dependency" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::PrivateSourceAuthenticationFailure)
      end
    end

    context "with an invalid package manager requirement in the package.json" do
      let(:project_name) { "pnpm/invalid_package_manager" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::DependencyFileNotResolvable)
      end
    end

    context "with a registry resolution that returns err_pnpm_tarball_integrity response" do
      let(:dependency_name) { "lodash" }
      let(:version) { "22.2.0" }
      let(:previous_version) { "^20.10.5" }
      let(:requirements) do
        [{
          file: "package.json",
          requirement: "22.2.0",
          groups: ["devDependencies"],
          source: nil
        }]
      end
      let(:previous_requirements) do
        [{
          file: "package.json",
          requirement: "^20.10.5",
          groups: ["devDependencies"],
          source: nil
        }]
      end

      let(:project_name) { "pnpm/tarball_integrity" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::DependencyFileNotResolvable)
      end
    end

    context "with a registry resolution that returns err_pnpm_patch_not_applied response" do
      let(:dependency_name) { "@nx/js" }
      let(:version) { "19.5.7" }
      let(:previous_version) { "18.0.2" }
      let(:requirements) do
        [{
          file: "package.json",
          requirement: "19.5.7",
          groups: ["patchedDependencies"],
          source: nil
        }]
      end
      let(:previous_requirements) do
        [{
          file: "package.json",
          requirement: "18.0.2",
          groups: ["patchedDependencies"],
          source: nil
        }]
      end

      let(:project_name) { "pnpm/patch_not_applied" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::DependencyFileNotResolvable)
      end
    end

    context "when pnpm returns ERR_PNPM_TRUST_DOWNGRADE" do
      let(:project_name) { "pnpm/simple" }

      let(:trust_downgrade_error_message) do
        "ERR_PNPM_TRUST_DOWNGRADE  High-risk trust downgrade for " \
          "\"fetch-factory@0.0.2\" (possible package takeover)\n\n" \
          "This error happened while installing a direct dependency\n\n" \
          "Trust checks are based solely on publish date, not semver."
      end

      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
          .and_raise(
            Dependabot::SharedHelpers::HelperSubprocessFailed.new(
              message: trust_downgrade_error_message,
              error_context: {}
            )
          )
      end

      it "raises an InconsistentRegistryResponse error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(
            Dependabot::InconsistentRegistryResponse,
            /pnpm trust downgrade detected for "fetch-factory@0.0.2"/
          )
      end
    end

    context "when pnpm returns ERR_PNPM_INVALID_DEPENDENCY_NAME" do
      let(:project_name) { "pnpm/simple" }

      let(:invalid_dependency_name_error_message) do
        "ERR_PNPM_INVALID_DEPENDENCY_NAME  Invalid dependency name \"foo bar\": " \
          "invalid name: \"foo bar\""
      end

      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
          .and_raise(
            Dependabot::SharedHelpers::HelperSubprocessFailed.new(
              message: invalid_dependency_name_error_message,
              error_context: {}
            )
          )
      end

      it "raises a DependencyNotFound error with the captured invalid dep name" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::DependencyNotFound, /foo bar/)
      end
    end

    context "with a registry resolution that returns err_pnpm_unsupported_platform response" do
      let(:dependency_name) { "@swc/core-linux-arm-gnueabihf" }
      let(:version) { "1.7.11" }
      let(:previous_version) { "1.3.56" }
      let(:requirements) do
        [{
          file: "package.json",
          requirement: "1.7.11",
          groups: ["optionalDependencies"],
          source: nil
        }]
      end
      let(:previous_requirements) do
        [{
          file: "package.json",
          requirement: "1.3.56",
          groups: ["optionalDependencies"],
          source: nil
        }]
      end

      let(:project_name) { "pnpm/unsupported_platform" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::ToolVersionNotSupported)
      end
    end

    context "when there is a private repo we don't have access to and returns a 4xx error" do
      let(:project_name) { "pnpm/private_repo_no_access" }
      let(:dependency_name) { "@dsp-testing/node" }
      let(:version) { "1.0.4" }
      let(:previous_version) { "1.0.3" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::PrivateSourceAuthenticationFailure)
      end
    end

    context "with a private git dep we don't have access to" do
      let(:dependency_name) { "cross-fetch" }
      let(:version) { "4.0.0" }
      let(:previous_version) { "3.1.5" }
      let(:requirements) do
        [{
          file: "package.json",
          requirement: "^4.0.0",
          groups: ["dependencies"],
          source: nil
        }]
      end
      let(:previous_requirements) do
        [{
          file: "package.json",
          requirement: "^3.1.5",
          groups: ["dependencies"],
          source: nil
        }]
      end

      let(:project_name) { "pnpm/github_dependency_private" }

      # pnpm 12 reuses the commit in the lockfile and makes no request, so it succeeds here, but a repository
      # pinned to pnpm 10 or 11 still re-resolves the dependency and gets this error, which is replayed.
      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(
            message: fixture("pnpm_errors", "pnpm11", "github_dependency_private.txt"),
            error_context: {}
          )
        )
      end

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::GitDependenciesNotReachable) do |error|
          expect(error.dependency_urls)
            .to eq(
              [
                "https://github.com/dependabot-fixtures/pnpm_github_dependency_private"
              ]
            )
        end
      end
    end

    context "when there is a private repo returns a 5xx error" do
      let(:project_name) { "pnpm/private_repo_with_server_error" }
      let(:dependency_name) { "@dsp-testing/is-positive" }
      let(:version) { "3.1.1" }
      let(:previous_version) { "3.1.0" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::PrivateSourceAuthenticationFailure)
      end
    end

    context "with a private git dep we don't have access to in PNPM v8" do
      let(:dependency_name) { "cross-fetch" }
      let(:version) { "4.0.0" }
      let(:previous_version) { "3.1.5" }
      let(:requirements) do
        [{
          file: "package.json",
          requirement: "^4.0.0",
          groups: ["dependencies"],
          source: nil
        }]
      end
      let(:previous_requirements) do
        [{
          file: "package.json",
          requirement: "^3.1.5",
          groups: ["dependencies"],
          source: nil
        }]
      end

      let(:project_name) { "pnpm/github_dependency_private_v8" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::GitDependenciesNotReachable) do |error|
          expect(error.dependency_urls)
            .to eq(
              [
                "https://github.com/dependabot-fixtures/pnpm_github_dependency_private"
              ]
            )
        end
      end
    end

    context "with an err_pnpm_meta_fetch_fail response" do
      let(:project_name) { "pnpm/meta_fetch_fail" }

      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_raise(
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(
            message: fixture("pnpm_errors", "pnpm11", "network_error.txt"),
            error_context: {}
          )
        )
      end

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::DependencyFileNotResolvable, /fetch failed/)
      end
    end

    context "with a registry resolution that returns missing_workspace_package response" do
      let(:dependency_name) { "@storybook/react-vite" }
      let(:version) { "8.2.9" }
      let(:previous_version) { "8.1.1" }
      let(:requirements) do
        [{
          file: "package.json",
          requirement: "8.2.9",
          groups: ["optionalDependencies"],
          source: nil
        }]
      end
      let(:previous_requirements) do
        [{
          file: "package.json",
          requirement: "8.1.1",
          groups: ["optionalDependencies"],
          source: nil
        }]
      end

      let(:project_name) { "pnpm/missing_workspace_package" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::DependencyFileNotResolvable)
      end
    end

    context "with a registry resolution that returns missing_workspace_dir_package response" do
      let(:dependency_name) { "webpack" }
      let(:version) { "5.94.0" }
      let(:previous_version) { "5.93.0" }
      let(:requirements) do
        [{
          file: "package.json",
          requirement: "5.94.0",
          groups: ["dependencies"],
          source: nil
        }]
      end
      let(:previous_requirements) do
        [{
          file: "package.json",
          requirement: "5.93.0",
          groups: ["dependencies"],
          source: nil
        }]
      end

      let(:project_name) { "pnpm/missing_workspace_dir_package" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::DependencyFileNotResolvable)
      end
    end

    context "with a GHPR registry incorrectly configured including the scope" do
      let(:dependency_name) { "@dsp-testing/inner-source-top-secret-npm-2" }
      let(:version) { "1.0.9" }
      let(:previous_version) { "1.0.8" }
      let(:requirements) do
        [{
          file: "package.json",
          requirement: "1.0.9",
          groups: ["dependencies"],
          source: nil
        }]
      end
      let(:previous_requirements) do
        [{
          file: "package.json",
          requirement: "1.0.8",
          groups: ["dependencies"],
          source: nil
        }]
      end

      let(:project_name) { "pnpm/private_registry_ghpr" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::PrivateSourceAuthenticationFailure)
      end
    end

    context "with a private registry with no configuration" do
      let(:dependency_name) { "next" }
      let(:version) { "14.2.4" }
      let(:previous_version) { "13.2.4" }
      let(:requirements) do
        [{
          file: "package.json",
          requirement: "^14.2.4",
          groups: ["dependencies"],
          source: nil
        }]
      end
      let(:previous_requirements) do
        [{
          file: "package.json",
          requirement: "^13.2.4",
          groups: ["dependencies"],
          source: nil
        }]
      end

      let(:project_name) { "pnpm/private_registry_no_config" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::DependencyNotFound)
      end
    end

    context "with a dependency resolution that returns Invalid package.json response" do
      let(:project_name) { "pnpm/invalid_json" }

      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
          .and_raise(
            Dependabot::SharedHelpers::HelperSubprocessFailed.new(
              message: "ERR_PNPM_INVALID_PACKAGE_JSON  Invalid package.json in package " \
                       "\"src-ahqstore-types/pkg\": Unexpected end of JSON input",
              error_context: {}
            )
          )
      end

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::DependencyFileNotResolvable)
      end
    end

    context "with a dependency resolution that returns invalid YAML response" do
      let(:dependency_name) { "@mdx-js/react" }
      let(:version) { "3.0.2" }
      let(:previous_version) { "^3.0.1" }
      let(:requirements) do
        [{
          file: "package.json",
          requirement: "3.0.2",
          groups: ["Dependencies"],
          source: nil
        }]
      end
      let(:previous_requirements) do
        [{
          file: "package.json",
          requirement: "^3.0.1",
          groups: ["Dependencies"],
          source: nil
        }]
      end

      let(:project_name) { "pnpm/invalid_yaml" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::DependencyFileNotResolvable)
      end
    end

    context "with a dependency resolution that returns unexpected store response" do
      let(:dependency_name) { "hexo" }
      let(:version) { "7.3.1" }
      let(:previous_version) { "^7.3.0" }
      let(:requirements) do
        [{
          file: "package.json",
          requirement: "7.3.1",
          groups: ["Dependencies"],
          source: nil
        }]
      end
      let(:previous_requirements) do
        [{
          file: "package.json",
          requirement: "^7.3.0",
          groups: ["Dependencies"],
          source: nil
        }]
      end

      let(:project_name) { "pnpm/unexpected_store" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::DependencyFileNotResolvable)
      end
    end

    context "with a dependency resolution that returns unmet peer deps response" do
      let(:dependency_name) { "clsx" }
      let(:version) { "2.2.2" }
      let(:previous_version) { "^2.1.1" }
      let(:requirements) do
        [{
          file: "package.json",
          requirement: "^2.1.1",
          groups: ["peerDependencies"],
          source: nil
        }]
      end
      let(:previous_requirements) do
        [{
          file: "package.json",
          requirement: "2.2.2",
          groups: ["peerDependencies"],
          source: nil
        }]
      end

      let(:project_name) { "pnpm/unmet_peer_deps" }

      it "raises a helpful error" do
        expect { updated_pnpm_lock_content }
          .to raise_error(Dependabot::DependencyFileNotResolvable)
      end
    end
  end

  describe "lockfile updates" do
    context "when updating a regular package dependency" do
      let(:project_name) { "pnpm/catalog_prettier" }
      let(:dependencies) do
        [
          create_dependency(
            name: "prettier",
            required_version: "3.3.3",
            previous_required_version: "3.3.0",
            version: "3.3.3",
            file: "pnpm-workspace.yaml"
          )
        ]
      end

      let(:pnpm_lock) do
        files.find { |f| f.name == "pnpm-workspace.yaml" }
      end

      context "when the manifest on disk no longer matches the dependency files" do
        # The update checker runs `pnpm update` in the same working tree
        # before the FileUpdater. On a catalog dependency that rewrote the
        # root package.json from `catalog:` to a pinned version.
        let(:pnpm_lock) { files.find { |f| f.name == "pnpm-lock.yaml" } }
        let(:workspace_files) do
          {
            "pnpm-workspace.yaml" => "packages:\n  - packages/*\n\ncatalog:\n  prettier: 3.3.3\n"
          }
        end

        before do
          Dir.chdir(repo_contents_path) do
            manifest = JSON.parse(File.read("package.json"))
            manifest["devDependencies"]["prettier"] = "3.3.3"
            File.write("package.json", JSON.pretty_generate(manifest))
            Dependabot::SharedHelpers.run_shell_command("git commit -am leftover")
          end
        end

        it "keeps the catalog specifier in the lockfile" do
          lockfile = YAML.safe_load(updated_pnpm_lock_content)

          expect(lockfile.dig("importers", ".", "devDependencies", "prettier", "specifier")).to eq("catalog:")
          expect(lockfile.dig("importers", ".", "devDependencies", "prettier", "version")).to eq("3.3.3")
          expect(lockfile.dig("catalogs", "default", "prettier", "version")).to eq("3.3.3")
        end
      end

      context "when pnpm updates followed by install for non catalog dependencies" do
        let(:workspace_files) do
          {
            "pnpm-workspace.yaml" => "catalogs:\n    prettier:\n    version: 3.3.3\n"
          }
        end

        it "uses pnpm update followed by install" do
          expect(Dependabot::NpmAndYarn::Helpers).not_to receive(:run_pnpm_command)
            .with(
              "update prettier@3.3.3  --lockfile-only --no-save -r",
              { fingerprint: "update <dependency_updates>  --lockfile-only --no-save -r" }
            )
          expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
            .with("install --lockfile-only")
            .ordered

          updated_pnpm_lock_content
        end
      end

      context "when updating a regular package dependency" do
        it "uses pnpm update followed by install" do
          expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
            .with(
              "update prettier@3.3.3  --lockfile-only --no-save -r",
              { fingerprint: "update <dependency_updates>  --lockfile-only --no-save -r" }
            )
            .ordered
          expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
            .with("install --lockfile-only")
            .ordered
          expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
            .with(
              "-r --include-workspace-root update prettier --depth 9999 --lockfile-only",
              { fingerprint: "-r --include-workspace-root update <dependency_name> --depth 9999 --lockfile-only" }
            )
            .ordered
            .and_return("")
          expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
            .with("-v", { fingerprint: "-v" })
            .ordered
            .and_return("11.25.0")
          expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
            .with("audit --fix=update", { fingerprint: "audit --fix=update" })
            .ordered
            .and_return("")
          expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
            .with("install --lockfile-only")
            .ordered

          updated_pnpm_lock_content
        end
      end
    end
  end

  describe "when the requirement was widened by adding an alternative" do
    let(:project_name) { "pnpm/simple" }
    let(:version) { "0.0.2" }
    let(:requirements) do
      [{ file: "package.json", requirement: "^0.0.1 || ^0.0.2", groups: ["dependencies"], source: nil }]
    end
    let(:previous_requirements) do
      [{ file: "package.json", requirement: "^0.0.1", groups: ["dependencies"], source: nil }]
    end
    let(:commands) { [] }
    let(:package_json_at_update) { [] }

    before do
      allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, *_args|
        commands << command.split.first(2).join(" ")
        package_json_at_update << File.read("package.json") if command.include?("--no-save")
        ""
      end
    end

    # The locked version still satisfies the widened range, so pnpm only moves it when asked to while that range
    # is in the manifest
    context "when the lockfile stays behind the new version" do
      it "runs the update again once the manifest has the widened range" do
        updated_pnpm_lock_content

        expect(commands.first(3))
          .to eq(["update fetch-factory@0.0.2", "install --lockfile-only", "update fetch-factory@0.0.2"])
        requirements_seen = package_json_at_update.first(2).map do |content|
          JSON.parse(content).dig("dependencies", "fetch-factory")
        end
        expect(requirements_seen).to eq(["^0.0.1", "^0.0.1 || ^0.0.2"])
      end
    end

    context "when the importer already has the new version" do
      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
          .with("install --lockfile-only") do
            locked_at_old_version = "specifier: ^0.0.1\n    version: 0.0.1"
            locked_at_new_version = "specifier: ^0.0.1 || ^0.0.2\n    version: 0.0.2"
            File.write("pnpm-lock.yaml", File.read("pnpm-lock.yaml").sub(locked_at_old_version, locked_at_new_version))
            ""
          end
      end

      it "updates only once" do
        updated_pnpm_lock_content

        expect(commands.count { |c| c.start_with?("update fetch-factory") }).to eq(1)
      end
    end

    context "when the new version is only in the lockfile for something else" do
      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
          .with("install --lockfile-only") do
            commands << "install --lockfile-only"
            other_entry = "\n  /fetch-factory@0.0.2:\n    resolution: {integrity: sha512-other}\n    dev: false\n"
            File.write("pnpm-lock.yaml", File.read("pnpm-lock.yaml").rstrip + "\n" + other_entry)
            ""
          end
      end

      it "still updates, because the dependency itself is locked to the old version" do
        updated_pnpm_lock_content

        expect(commands.first(3))
          .to eq(["update fetch-factory@0.0.2", "install --lockfile-only", "update fetch-factory@0.0.2"])
      end
    end
  end

  describe "when the widened requirement is in a workspace package" do
    let(:project_name) { "pnpm/simple" }
    let(:version) { "0.0.2" }
    let(:requirements) do
      [{ file: "packages/a/package.json", requirement: "^0.0.1 || ^0.0.2", groups: ["dependencies"], source: nil }]
    end
    let(:previous_requirements) do
      [{ file: "packages/a/package.json", requirement: "^0.0.1", groups: ["dependencies"], source: nil }]
    end
    let(:commands) { [] }
    let(:root_version) { "0.0.1" }
    let(:package_version) { "0.0.1" }
    let(:workspace_lockfile) do
      <<~YAML
        lockfileVersion: '6.0'

        importers:

          .:
            dependencies:
              fetch-factory:
                specifier: ^0.0.1
                version: #{root_version}

          packages/a:
            dependencies:
              fetch-factory:
                specifier: ^0.0.1 || ^0.0.2
                version: #{package_version}
      YAML
    end

    before do
      allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, *_args|
        commands << command.split.first(2).join(" ")
        File.write("pnpm-lock.yaml", workspace_lockfile) if command == "install --lockfile-only"
        ""
      end
    end

    context "when that package is still locked to the old version and another importer has the new one" do
      let(:root_version) { "0.0.2" }

      it "updates again" do
        updated_pnpm_lock_content

        expect(commands.first(3))
          .to eq(["update fetch-factory@0.0.2", "install --lockfile-only", "update fetch-factory@0.0.2"])
      end
    end

    context "when that package has the new version and another importer is still on the old one" do
      let(:package_version) { "0.0.2" }

      it "does not update again" do
        updated_pnpm_lock_content

        expect(commands.count { |c| c.start_with?("update fetch-factory@") }).to eq(1)
      end
    end
  end

  describe "when the widened requirement is a catalog entry used only by a child workspace" do
    let(:project_name) { "pnpm/catalog_monorepo" }
    let(:pnpm_lock) { files.find { |f| f.name == "pnpm-lock.yaml" } }
    let(:dependencies) do
      [
        create_dependency(
          name: "eslint",
          required_version: "^9.12.0 || ^10.0.0",
          previous_required_version: "^9.12.0",
          version: "10.0.0",
          file: "pnpm-workspace.yaml"
        )
      ]
    end
    let(:workspace_files) do
      { "pnpm-workspace.yaml" => files.find { |f| f.name == "pnpm-workspace.yaml" }.content }
    end
    let(:commands) { [] }
    let(:lockfile_change) { ->(lockfile) { lockfile } }

    before do
      allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, *_args|
        commands << command.split.first(2).join(" ")
        if command == "install --lockfile-only"
          File.write("pnpm-lock.yaml", lockfile_change.call(File.read("pnpm-lock.yaml")))
        end
        ""
      end
    end

    # The root importer does not use eslint, so only the catalog and the child importer say what it is locked to
    context "when the catalog is still locked to the old version" do
      it "updates again" do
        updated_pnpm_lock_content

        expect(commands.first(2)).to eq(["install --lockfile-only", "update eslint@10.0.0"])
      end
    end

    context "when the catalog and the child importer already have the new version" do
      let(:lockfile_change) do
        lambda do |lockfile|
          catalog_at_old = "eslint:\n      specifier: ^9.12.0\n      version: 9.12.0"
          catalog_at_new = "eslint:\n      specifier: ^9.12.0 || ^10.0.0\n      version: 10.0.0"
          lockfile.sub(catalog_at_old, catalog_at_new).sub("version: 9.12.0(jiti@2.4.0)", "version: 10.0.0(jiti@2.4.0)")
        end
      end

      it "does not update again" do
        updated_pnpm_lock_content

        expect(commands.grep(/\Aupdate eslint@/)).to be_empty
      end
    end

    context "when the lockfile has no catalogs section" do
      let(:lockfile_change) { ->(lockfile) { lockfile.sub(/^catalogs:\n.*?\n\nimporters:/m, "importers:") } }

      it "reads the importer that uses the dependency, and updates again" do
        updated_pnpm_lock_content

        expect(commands.first(2)).to eq(["install --lockfile-only", "update eslint@10.0.0"])
      end
    end
  end

  # Runs pnpm: the retry uses the same `update -r` command as the first update, which also moves the root importer
  describe "when a widened requirement is in the root package.json of a workspace" do
    let(:project_name) { "pnpm/widened_root_requirement_workspace" }
    let(:dependency_name) { "semver" }
    let(:version) { "7.7.2" }
    let(:previous_version) { "6.3.2" }
    let(:requirements) do
      [{ file: "package.json", requirement: "^5.7.0 || ^6.3.0 || ^7.7.2", groups: ["dependencies"], source: nil }]
    end
    let(:previous_requirements) do
      [{ file: "package.json", requirement: "^5.7.0 || ^6.3.0", groups: ["dependencies"], source: nil }]
    end

    it "locks the root importer to the new version" do
      root = YAML.safe_load_stream(updated_pnpm_lock_content).last.dig("importers", ".", "dependencies", "semver")

      expect(root).to eq("specifier" => "^5.7.0 || ^6.3.0 || ^7.7.2", "version" => "7.7.2")
    end
  end

  describe "when the lockfile has an environment document before the project document" do
    let(:project_name) { "pnpm/simple" }
    let(:version) { "0.0.2" }
    let(:requirements) do
      [{ file: "package.json", requirement: "^0.0.1 || ^0.0.2", groups: ["dependencies"], source: nil }]
    end
    let(:previous_requirements) do
      [{ file: "package.json", requirement: "^0.0.1", groups: ["dependencies"], source: nil }]
    end
    let(:commands) { [] }

    before do
      allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, *_args|
        commands << command.split.first(2).join(" ")
        if command == "install --lockfile-only"
          environment = "---\nlockfileVersion: '9.0'\nimporters:\n  .:\n    configDependencies: {}\n---\n"
          other_entry = "\n  /fetch-factory@0.0.2:\n    resolution: {integrity: sha512-other}\n    dev: false\n"
          File.write("pnpm-lock.yaml", "#{environment}#{File.read('pnpm-lock.yaml').rstrip}\n#{other_entry}")
        end
        ""
      end
    end

    it "reads the project document, which is the last one" do
      updated_pnpm_lock_content

      expect(commands.first(3))
        .to eq(["update fetch-factory@0.0.2", "install --lockfile-only", "update fetch-factory@0.0.2"])
    end
  end

  describe "when a catalog requirement already allows the new version" do
    let(:project_name) { "pnpm/catalog_prettier" }
    let(:pnpm_lock) { files.find { |f| f.name == "pnpm-lock.yaml" } }
    let(:dependencies) do
      [
        create_dependency(
          name: "prettier",
          required_version: "^3.3.0",
          previous_required_version: "^3.3.0",
          version: "3.3.3",
          file: "pnpm-workspace.yaml"
        )
      ]
    end
    let(:workspace_files) do
      { "pnpm-workspace.yaml" => files.find { |f| f.name == "pnpm-workspace.yaml" }.content }
    end
    let(:commands) { [] }

    before do
      allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, *_args|
        commands << command.split.first(2).join(" ")
        ""
      end
    end

    # Only the catalog file is written, and `pnpm install` keeps a locked version that the range allows
    context "when the lockfile stays behind the new version" do
      it "updates the dependency after the install" do
        updated_pnpm_lock_content

        expect(commands.first(2)).to eq(["install --lockfile-only", "update prettier@3.3.3"])
      end
    end

    context "when the catalog and the importer already have the new version" do
      # The package keys stay at 3.4.2, so searching the lockfile text for prettier@3.3.3 would find nothing: it is
      # the catalog and the importer that say the dependency is not behind
      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
          .with("install --lockfile-only") do
            catalogs = "catalogs:\n  default:\n    prettier:\n      specifier: ^3.3.0\n      version: 3.3.3\n\n" \
                       "importers:"
            importer_at_old = "specifier: 'catalog:'\n        version: 3.4.2"
            importer_at_new = "specifier: 'catalog:'\n        version: 3.3.3"
            lockfile = File.read("pnpm-lock.yaml").sub(importer_at_old, importer_at_new).sub("importers:", catalogs)
            File.write("pnpm-lock.yaml", lockfile)
            ""
          end
      end

      it "does not update it again" do
        updated_pnpm_lock_content

        expect(commands.grep(/\Aupdate prettier@/)).to be_empty
      end
    end

    context "when the lockfile has no catalogs section and the catalog-backed importer is behind" do
      # The new version is in the lockfile for something else, so a text search would find it
      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
          .with("install --lockfile-only") do
            commands << "install --lockfile-only"
            importer_at_old = "specifier: 'catalog:'\n        version: 3.4.2"
            importer_at_new = "specifier: 'catalog:'\n        version: 3.3.0"
            lockfile = File.read("pnpm-lock.yaml").sub(importer_at_old, importer_at_new)
            File.write("pnpm-lock.yaml", "#{lockfile.rstrip}\n\n  prettier@3.3.3: {}\n")
            ""
          end
      end

      it "reads the importer and updates it" do
        updated_pnpm_lock_content

        expect(commands.first(2)).to eq(["install --lockfile-only", "update prettier@3.3.3"])
      end
    end

    context "when a git dependency is updated together with the catalog dependency" do
      let(:files) do
        project_dependency_files(project_name).map do |file|
          next file unless file.name == "package.json"

          manifest = JSON.parse(file.content)
          manifest["dependencies"] = { "git-package" => "github:org/git-package#v1.0.0" }
          Dependabot::DependencyFile.new(name: file.name, content: JSON.pretty_generate(manifest))
        end
      end
      let(:git_source) do
        { type: "git", url: "https://github.com/org/git-package", branch: nil, ref: "v2.0.0" }
      end
      let(:dependencies) do
        [
          create_dependency(
            name: "prettier",
            required_version: "^3.3.0",
            previous_required_version: "^3.3.0",
            version: "3.3.3",
            file: "pnpm-workspace.yaml"
          ),
          Dependabot::Dependency.new(
            name: "git-package",
            version: "a" * 40,
            previous_version: "b" * 40,
            package_manager: "npm_and_yarn",
            requirements: [
              { file: "package.json", requirement: nil, groups: ["dependencies"], source: git_source }
            ],
            previous_requirements: [
              { file: "package.json", requirement: nil, groups: ["dependencies"],
                source: git_source.merge(ref: "v1.0.0") }
            ]
          )
        ]
      end
      let(:full_commands) { [] }

      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |command, *_args|
          full_commands << command
          ""
        end
      end

      it "updates only the dependency that is behind, not the git dependency" do
        updated_pnpm_lock_content

        updates = full_commands.select { |command| command.start_with?("update ") && command.include?("--no-save") }
        expect(updates).to eq(["update prettier@3.3.3  --lockfile-only --no-save -r"])
      end
    end

    context "when another declaration of the dependency changes" do
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "prettier",
            version: "3.3.3",
            package_manager: "npm_and_yarn",
            requirements: [
              { file: "pnpm-workspace.yaml", requirement: "^3.3.0", groups: ["dependencies"], source: nil },
              { file: "package.json", requirement: "3.3.3", groups: ["devDependencies"], source: nil }
            ],
            previous_requirements: [
              { file: "pnpm-workspace.yaml", requirement: "^3.3.0", groups: ["dependencies"], source: nil },
              { file: "package.json", requirement: "3.3.0", groups: ["devDependencies"], source: nil }
            ]
          )
        ]
      end

      it "still updates the catalog dependency after the install" do
        updated_pnpm_lock_content

        expect(commands.first(2)).to eq(["install --lockfile-only", "update prettier@3.3.3"])
      end
    end

    context "with several catalogs" do
      let(:catalogs_section) do
        "catalogs:\n  default:\n    prettier:\n      specifier: ^3.3.0\n      version: #{default_version}\n" \
          "  named:\n    prettier:\n      specifier: #{named_specifier}\n      version: #{named_version}\n\n" \
          "importers:"
      end
      let(:default_version) { "3.3.3" }
      let(:named_specifier) { "^3.3.0" }
      let(:named_version) { "3.3.0" }

      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
          .with("install --lockfile-only") do
            commands << "install --lockfile-only"
            File.write("pnpm-lock.yaml", File.read("pnpm-lock.yaml").sub("importers:", catalogs_section))
            ""
          end
      end

      context "when a catalog with the same range is still locked to the old version" do
        it "updates it, although the first catalog has the new version" do
          updated_pnpm_lock_content

          expect(commands.first(2)).to eq(["install --lockfile-only", "update prettier@3.3.3"])
        end
      end

      context "when the other catalog uses another range" do
        let(:named_specifier) { "^2.0.0" }
        let(:named_version) { "2.8.8" }

        it "does not update it again" do
          updated_pnpm_lock_content

          expect(commands.grep(/\Aupdate prettier@/)).to be_empty
        end
      end
    end

    context "when the catalog is locked to the old version and the new version is in the lockfile for something else" do
      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
          .with("install --lockfile-only") do
            commands << "install --lockfile-only"
            catalogs = "catalogs:\n  default:\n    prettier:\n      specifier: ^3.3.0\n      version: 3.3.0\n\n" \
                       "importers:"
            lockfile = File.read("pnpm-lock.yaml").sub("importers:", catalogs)
            File.write("pnpm-lock.yaml", "#{lockfile.rstrip}\n\n  prettier@3.3.3: {}\n")
            ""
          end
      end

      it "still updates it" do
        updated_pnpm_lock_content

        expect(commands.first(2)).to eq(["install --lockfile-only", "update prettier@3.3.3"])
      end
    end

    # An unused catalog entry still makes the dependency top-level, but pnpm 11.23+ refuses to pin a package that no
    # manifest declares
    context "when pnpm refuses to pin the dependency because nothing declares it directly" do
      let(:pinned_update) { "update prettier@3.3.3  --lockfile-only --no-save -r" }
      let(:unpinned_update) { "update prettier  --lockfile-only --no-save -r" }
      let(:fingerprint) { { fingerprint: "update <dependency_updates>  --lockfile-only --no-save -r" } }

      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
          .with(pinned_update, fingerprint)
          .and_raise(
            Dependabot::SharedHelpers::HelperSubprocessFailed.new(
              message: "ERR_PNPM_UPDATE_VERSION_ON_INDIRECT_DEP  \"prettier\" (requested \"3.3.3\") is not a " \
                       "direct dependency, so the requested version cannot be recorded.",
              error_context: {}
            )
          )
      end

      it "retries the update without a version" do
        expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
          .with(unpinned_update, fingerprint)

        updated_pnpm_lock_content
      end

      context "when the retry resolves a version above the requested one" do
        before do
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
            .with(unpinned_update, fingerprint) do
              File.write("pnpm-lock.yaml", File.read("pnpm-lock.yaml").gsub("3.4.2", "3.5.0"))
              ""
            end
        end

        it "refuses the lockfile" do
          expect { updated_pnpm_lock_content }.to raise_error(
            Dependabot::DependencyFileNotResolvable, /resolved prettier to 3\.5\.0, above the requested 3\.3\.3/
          )
        end
      end
    end
  end

  describe "when pnpm refuses to pin a transitive dependency" do
    let(:project_name) { "pnpm/no_lockfile_change" }
    let(:dependencies) { [dependency, transitive_dependency] }
    let(:transitive_dependency) do
      Dependabot::Dependency.new(
        name: "acorn",
        version: "6.7.3",
        previous_version: "6.4.2",
        requirements: [],
        previous_requirements: [],
        package_manager: "npm_and_yarn"
      )
    end
    let(:pinned_update) { "update fetch-factory@0.0.2 acorn@6.7.3  --lockfile-only --no-save -r" }
    let(:unpinned_update) { "update fetch-factory@0.0.2 acorn  --lockfile-only --no-save -r" }
    let(:fingerprint) { { fingerprint: "update <dependency_updates>  --lockfile-only --no-save -r" } }

    before do
      allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_return("")
      allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
        .with(pinned_update, fingerprint)
        .and_raise(
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(
            message: "ERR_PNPM_UPDATE_VERSION_ON_INDIRECT_DEP  \"acorn\" (requested \"6.7.3\") is not a " \
                     "direct dependency, so the requested version cannot be recorded.",
            error_context: {}
          )
        )
    end

    it "retries the update without a version for the transitive dependency only" do
      expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
        .with(pinned_update, fingerprint)
        .ordered
      expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
        .with(unpinned_update, fingerprint)
        .ordered
      expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
        .with("install --lockfile-only")
        .ordered

      updated_pnpm_lock_content
    end

    context "when the retry resolves the requested version" do
      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
          .with(unpinned_update, fingerprint) { rewrite_lockfile_acorn("6.7.3") }
      end

      it "returns the updated lockfile" do
        expect(updated_pnpm_lock_content).to include("acorn@6.7.3:")
      end
    end

    context "when the retry resolves a version other than the requested one" do
      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
          .with(unpinned_update, fingerprint) { rewrite_lockfile_acorn("6.8.0") }
      end

      it "refuses the lockfile" do
        expect { updated_pnpm_lock_content }.to raise_error(
          Dependabot::DependencyFileNotResolvable, /resolved acorn to 6\.8\.0, above the requested 6\.7\.3/
        )
      end
    end

    context "when the retry also resolves another occurrence above the requested version" do
      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
          .with(unpinned_update, fingerprint) { rewrite_lockfile_acorn("6.7.3", extra: "6.8.0") }
      end

      it "refuses the lockfile" do
        expect { updated_pnpm_lock_content }.to raise_error(
          Dependabot::DependencyFileNotResolvable, /resolved acorn to 6\.8\.0, above the requested 6\.7\.3/
        )
      end
    end

    context "when the retry also resolves another occurrence below the requested version" do
      before do
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command)
          .with(unpinned_update, fingerprint) { rewrite_lockfile_acorn("6.7.3", extra: "6.0.0") }
      end

      it "returns the updated lockfile" do
        expect(updated_pnpm_lock_content).to include("acorn@6.7.3:").and include("acorn@6.0.0:")
      end
    end

    # Stands in for pnpm in the temporary directory the update runs in: moves
    # the fixture's first edge to acorn onto `version`, and every other edge
    # onto `extra` when given.
    def rewrite_lockfile_acorn(version, extra: nil)
      content = File.read("pnpm-lock.yaml")
      block = content[/^  acorn@5\.2\.1:\n(?:    .*\n)+/].sub("5.2.1", version)
      content = content.gsub("acorn@5.2.1:", "acorn@#{version}:")
      if extra
        content = content.sub(block, "#{block}\n#{block.sub(version, extra)}")
        content = content.sub("  acorn@#{version}: {}\n", "  acorn@#{version}: {}\n\n  acorn@#{extra}: {}\n")
      end
      edges = [version, extra].compact
      edge = -1
      content = content.gsub("acorn: 5.2.1") { "acorn: #{edges[[edge += 1, edges.size - 1].min]}" }
      File.write("pnpm-lock.yaml", content)
      ""
    end
  end

  describe "security_updates_only flag" do
    let(:project_name) { "pnpm/simple" }
    let(:files) { project_dependency_files(project_name) }

    # Default the running pnpm to 11.0.0, where both `minimumReleaseAge` (added in
    # 10.16) and `minimumReleaseAgeStrict` (added in 11.0) are supported. Version
    # gating is exercised in "when the running pnpm version gates the release-age gate".
    before do
      allow(Dependabot::NpmAndYarn::Helpers)
        .to receive(:pnpm_version).and_return(Dependabot::NpmAndYarn::Version.new("11.0.0"))
    end

    context "when security_updates_only is true" do
      let(:updater) do
        described_class.new(
          dependency_files: files,
          dependencies: dependencies,
          credentials: credentials,
          repo_contents_path: repo_contents_path,
          security_updates_only: true
        )
      end

      it "passes --config.minimum-release-age=0 --config.minimum-release-age-strict=false to pnpm update" do
        expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
          # Override any minimumReleaseAge set in pnpm-workspace.yaml: security fixes must not be
          # blocked by a release-age gate the user configured for regular updates.
          expect(cmd).to include("--config.minimum-release-age=0")
          expect(cmd).to include("--config.minimum-release-age-strict=false")
          ""
        end.at_least(:once)

        updater.send(:run_pnpm_update_packages)
      end

      it "passes --config.minimum-release-age=0 --config.minimum-release-age-strict=false to pnpm install" do
        expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
          expect(cmd).to include("--config.minimum-release-age=0")
          expect(cmd).to include("--config.minimum-release-age-strict=false")
          ""
        end

        updater.send(:run_pnpm_install)
      end

      it "does not trust the lockfile, leaving the repo's verification policy alone" do
        allow(Dependabot::NpmAndYarn::Helpers)
          .to receive(:pnpm_version).and_return(Dependabot::NpmAndYarn::Version.new("11.3.0"))
        commands = []
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
          commands << cmd
          ""
        end

        updated_pnpm_lock_content

        expect(commands).not_to be_empty
        expect(commands.join(" ")).not_to include("trust-lockfile")
      end
    end

    context "when security_updates_only is false (default)" do
      it "does not pass --config.minimum-release-age=0 to pnpm update" do
        expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
          expect(cmd).not_to include("--config.minimum-release-age=0")
          ""
        end

        updater.send(:run_pnpm_update_packages)
      end

      it "does not pass --config.minimum-release-age=0 to pnpm install" do
        expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
          expect(cmd).not_to include("--config.minimum-release-age=0")
          ""
        end

        updater.send(:run_pnpm_install)
      end
    end

    context "when update_cooldown sets a release-age floor (regular update)" do
      let(:updater) do
        described_class.new(
          dependency_files: files,
          dependencies: dependencies,
          credentials: credentials,
          repo_contents_path: repo_contents_path,
          release_age_days: 7
        )
      end

      it "passes minimumReleaseAge in minutes (days * 1440) to pnpm update" do
        expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
          expect(cmd).to include("--config.minimum-release-age=10080")
          expect(cmd).to include("--config.minimum-release-age-strict=false")
          ""
        end.at_least(:once)

        updater.send(:run_pnpm_update_packages)
      end

      it "routes the deep-update fallback through the release-age gate" do
        expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
          expect(cmd).to include("--depth 9999")
          expect(cmd).not_to include("Infinity")
          expect(cmd).to include("--config.minimum-release-age=10080")
          ""
        end.at_least(:once)

        updater.send(:run_pnpm_deep_update_fallback)
      end

      it "routes the audit-fix fallback through the release-age gate" do
        allow(Dir).to receive(:glob).and_return([])
        pnpm_lock = Dependabot::DependencyFile.new(name: "pnpm-lock.yaml", content: "original")
        gated = false
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
          gated ||= cmd.include?("audit --fix") && cmd.include?("--config.minimum-release-age=10080")
          ""
        end

        updater.send(:run_pnpm_audit_fix_fallback, pnpm_lock, "original")
        expect(gated).to be(true)
      end

      it "retries without the gate when pnpm raises ERR_PNPM_MISSING_TIME" do
        call_count = 0
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
          call_count += 1
          if call_count == 1
            expect(cmd).to include("--config.minimum-release-age=10080")
            raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
              message: "ERR_PNPM_MISSING_TIME  The metadata of etag is missing the \"time\" field",
              error_context: {}
            )
          end
          expect(cmd).not_to include("--config.minimum-release-age")
          ""
        end

        updater.send(:run_pnpm_update_packages)
        expect(call_count).to eq(2)
      end

      # Regression coverage for dependabot/dependabot-core#15937 on pnpm too old for
      # `trustLockfile` (added in 11.3): the gate is dropped rather than failing the
      # update, because the offending entries are ones Dependabot cannot fix.
      it "retries without the gate when pnpm reports a lockfile-verification violation" do
        commands = []
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
          commands << cmd
          if commands.one?
            raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
              message: "[ERR_PNPM_MINIMUM_RELEASE_AGE_VIOLATION] 1 lockfile entries failed verification: " \
                       "esrap@2.3.4 was published at 2026-08-14T20:24:13.000Z",
              error_context: {}
            )
          end
          ""
        end

        updated_pnpm_lock_content

        # The deep-update fallback issues its own gated command, so scope to the
        # `update --no-save` pair: the gated attempt and its ungated retry.
        updates = commands.select { |cmd| cmd.include?("--no-save") }
        expect(updates.length).to eq(2)
        expect(updates.first).to include("--config.minimum-release-age=10080")
        expect(updates.last).not_to include("--config.minimum-release-age")
      end

      context "when the repo sets its own minimumReleaseAge" do
        let(:files) do
          project_dependency_files(project_name) +
            [Dependabot::DependencyFile.new(name: "pnpm-workspace.yaml", content: "minimumReleaseAge: 1440\n")]
        end

        it "reports the gate the retry falls back to, rather than implying none" do
          allow(Dependabot.logger).to receive(:warn)
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
            if cmd.include?("--config.minimum-release-age=10080")
              raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                message: "[ERR_PNPM_MINIMUM_RELEASE_AGE_VIOLATION] 1 lockfile entries failed verification",
                error_context: {}
              )
            end
            ""
          end

          updated_pnpm_lock_content

          expect(Dependabot.logger)
            .to have_received(:warn)
            .with(/falls back to the repo's own minimumReleaseAge \(1440 minutes\)/)
            .at_least(:once)
        end

        # The retry runs under the repo's gate again. On pnpm 12.3+ that gate is
        # strict by default and refuses `--no-save`, so strict has to stay off.
        it "keeps strict mode off on the --no-save retry and says so" do
          allow(Dependabot.logger).to receive(:warn)
          commands = []
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
            commands << cmd
            if cmd.include?("--config.minimum-release-age=10080")
              raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                message: "[ERR_PNPM_MINIMUM_RELEASE_AGE_VIOLATION] 1 lockfile entries failed verification",
                error_context: {}
              )
            end
            ""
          end

          updater.send(:run_pnpm_update_packages)

          expect(commands.length).to eq(2)
          expect(commands.last).not_to include("--config.minimum-release-age=")
          expect(commands.last).to include("--config.minimum-release-age-strict=false")
          expect(Dependabot.logger)
            .to have_received(:warn).with(/strict mode kept off because pnpm refuses to combine it with --no-save/)
        end
      end

      it "does not trust the lockfile on pnpm older than 11.3" do
        commands = []
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
          commands << cmd
          ""
        end

        updated_pnpm_lock_content

        expect(commands).not_to be_empty
        expect(commands.join(" ")).not_to include("trust-lockfile")
      end

      # On pnpm 11.3+ the cooldown is kept and the existing lockfile is trusted, so
      # an entry a human committed inside the window no longer costs the whole gate.
      context "when the running pnpm supports trustLockfile" do
        before do
          allow(Dependabot::NpmAndYarn::Helpers)
            .to receive(:pnpm_version).and_return(Dependabot::NpmAndYarn::Version.new("11.3.0"))
        end

        it "keeps the gate and trusts entries already in the lockfile" do
          commands = []
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
            commands << cmd
            ""
          end

          updated_pnpm_lock_content

          gated = commands.select { |cmd| cmd.include?("--config.minimum-release-age=10080") }
          expect(gated).not_to be_empty
          expect(gated).to all(include("--config.trust-lockfile=true"))
        end

        context "when the repo sets trustLockfile itself" do
          let(:files) do
            project_dependency_files(project_name) +
              [Dependabot::DependencyFile.new(name: "pnpm-workspace.yaml", content: "trustLockfile: false\n")]
          end

          it "leaves the repo's lockfile-verification policy untouched" do
            commands = []
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
              commands << cmd
              ""
            end

            updated_pnpm_lock_content

            expect(commands).not_to be_empty
            expect(commands.join(" ")).not_to include("trust-lockfile=true")
          end
        end

        context "when the repo configures trustPolicy" do
          let(:files) do
            project_dependency_files(project_name) +
              [Dependabot::DependencyFile.new(
                name: "pnpm-workspace.yaml", content: "trustPolicy: 'no-downgrade'\n"
              )]
          end

          it "does not disable the repo's supply-chain verification" do
            commands = []
            allow(Dependabot.logger).to receive(:info)
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
              commands << cmd
              ""
            end

            updated_pnpm_lock_content

            expect(commands).not_to be_empty
            expect(commands.join(" ")).not_to include("trust-lockfile")
            expect(Dependabot.logger)
              .to have_received(:info).with(/pnpm-workspace\.yaml sets trustPolicy/).at_least(:once)
          end
        end

        context "when the repo configures trustPolicy in flow style" do
          let(:files) do
            project_dependency_files(project_name) +
              [Dependabot::DependencyFile.new(
                name: "pnpm-workspace.yaml", content: "{ trustPolicy: no-downgrade }\n"
              )]
          end

          it "does not disable the repo's supply-chain verification" do
            commands = []
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
              commands << cmd
              ""
            end

            updated_pnpm_lock_content

            expect(commands).not_to be_empty
            expect(commands.join(" ")).not_to include("trust-lockfile")
          end
        end
      end

      # pnpm raises the same code when a newly resolved version is too young;
      # retrying without the gate there would admit the release the cooldown exists
      # to reject.
      it "does not retry when the violation is not from lockfile verification" do
        commands = []
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
          commands << cmd
          if cmd.start_with?("update ")
            raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
              message: "[ERR_PNPM_MINIMUM_RELEASE_AGE_VIOLATION] no version of foo satisfies " \
                       "the minimumReleaseAge constraint",
              error_context: {}
            )
          end
          ""
        end

        expect { updated_pnpm_lock_content }.to raise_error(StandardError)
        expect(commands.count { |cmd| cmd.include?("--no-save") }).to eq(1)
      end

      # Regression coverage for dependabot/dependabot-core#13165: when a repo sets
      # `minimumReleaseAge` in pnpm-workspace.yaml *and* a Dependabot `cooldown`,
      # the longest release-age of the two takes precedence so neither policy is
      # silently weakened.
      context "when pnpm-workspace.yaml already sets minimumReleaseAge" do
        context "when the user uses flow-style YAML with native exemptions" do
          let(:workspace_content) do
            "{ minimumReleaseAge: 20160, minimumReleaseAgeExclude: ['#{dependency_name}@#{version}'] }\n"
          end
          let(:workspace_files) { { "pnpm-workspace.yaml" => workspace_content } }
          let(:files) do
            project_dependency_files(project_name) +
              [Dependabot::DependencyFile.new(name: "pnpm-workspace.yaml", content: workspace_content)]
          end

          it "retains the native window and exemptions during lockfile generation" do
            commands = []
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
              commands << cmd
              expect(YAML.safe_load_file("pnpm-workspace.yaml")).to eq(YAML.safe_load(workspace_content))
              ""
            end

            updated_pnpm_lock_content

            expect(commands).not_to be_empty
            expect(commands.join(" ")).not_to include("--config.minimum-release-age=")
            expect(commands.join(" ")).not_to include("minimum-release-age-exclude")
          end
        end

        context "when the user's gate is longer than the cooldown" do
          let(:files) do
            project_dependency_files(project_name) +
              [Dependabot::DependencyFile.new(name: "pnpm-workspace.yaml", content: "minimumReleaseAge: 20160\n")]
          end

          it "leaves the explicit pnpm-workspace.yaml value untouched and only turns strict off" do
            expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
              # User's 20160 (14 days) is longer than the 10080 (7 day) cooldown, so pnpm
              # keeps the user's own value and no age override is injected. Strict mode
              # still has to go: it refuses `--no-save` outright on pnpm 12.3+.
              expect(cmd).not_to include("--config.minimum-release-age=")
              expect(cmd).to include("--config.minimum-release-age-strict=false")
              ""
            end.at_least(:once)

            updater.send(:run_pnpm_update_packages)
          end
        end

        context "when the cooldown is longer than the user's gate" do
          let(:files) do
            project_dependency_files(project_name) +
              [Dependabot::DependencyFile.new(name: "pnpm-workspace.yaml", content: "minimumReleaseAge: 4320\n")]
          end

          it "overrides with the longer cooldown value" do
            expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
              # Cooldown 10080 (7 days) is longer than the user's 4320 (3 days), so it wins.
              expect(cmd).to include("--config.minimum-release-age=10080")
              expect(cmd).to include("--config.minimum-release-age-strict=false")
              ""
            end.at_least(:once)

            updater.send(:run_pnpm_update_packages)
          end
        end

        context "when the user's gate is set via .npmrc and is shorter than the cooldown" do
          let(:files) do
            project_dependency_files(project_name) +
              [Dependabot::DependencyFile.new(name: ".npmrc", content: "minimum-release-age=1440\n")]
          end

          it "overrides with the longer cooldown value" do
            expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
              expect(cmd).to include("--config.minimum-release-age=10080")
              ""
            end.at_least(:once)

            updater.send(:run_pnpm_update_packages)
          end
        end

        context "when the cooldown equals the user's gate" do
          let(:files) do
            project_dependency_files(project_name) +
              [Dependabot::DependencyFile.new(name: "pnpm-workspace.yaml", content: "minimumReleaseAge: 10080\n")]
          end

          it "leaves the shared value untouched (no redundant override) and only turns strict off" do
            expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
              expect(cmd).not_to include("--config.minimum-release-age=")
              expect(cmd).to include("--config.minimum-release-age-strict=false")
              ""
            end.at_least(:once)

            updater.send(:run_pnpm_update_packages)
          end
        end
      end
    end

    context "when no cooldown is configured but the repo sets its own minimumReleaseAge" do
      let(:files) do
        project_dependency_files(project_name) +
          [Dependabot::DependencyFile.new(name: "pnpm-workspace.yaml", content: "minimumReleaseAge: 4320\n")]
      end

      it "turns strict mode off without adding an age override" do
        expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
          expect(cmd).not_to include("--config.minimum-release-age=")
          expect(cmd).to include("--config.minimum-release-age-strict=false")
          ""
        end.at_least(:once)

        updater.send(:run_pnpm_update_packages)
      end

      it "leaves strict mode alone for install, which has no --no-save conflict" do
        expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
          expect(cmd).not_to include("minimum-release-age")
          ""
        end

        updater.send(:run_pnpm_install)
      end

      context "when the repo enables minimumReleaseAgeStrict itself" do
        let(:files) do
          project_dependency_files(project_name) +
            [Dependabot::DependencyFile.new(
              name: "pnpm-workspace.yaml",
              content: "minimumReleaseAge: 4320\nminimumReleaseAgeStrict: true\n"
            )]
        end

        it "logs once that strict mode does not hold for the --no-save update" do
          allow(Dependabot.logger).to receive(:info)
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_return("")

          2.times { updater.send(:run_pnpm_update_packages) }

          expect(Dependabot.logger)
            .to have_received(:info).with(/sets minimumReleaseAgeStrict: true, but strict mode/).once
        end
      end

      context "when the running pnpm supports trustLockfile" do
        before do
          allow(Dependabot::NpmAndYarn::Helpers)
            .to receive(:pnpm_version).and_return(Dependabot::NpmAndYarn::Version.new("11.3.0"))
        end

        it "trusts entries already in the lockfile, on every command" do
          commands = []
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
            commands << cmd
            ""
          end

          updater.send(:run_pnpm_update_packages)
          updater.send(:run_pnpm_install)

          expect(commands.length).to eq(2)
          expect(commands).to all(include("--config.trust-lockfile=true"))
        end

        context "when the repo sets trustLockfile itself" do
          let(:files) do
            project_dependency_files(project_name) +
              [Dependabot::DependencyFile.new(
                name: "pnpm-workspace.yaml",
                content: "minimumReleaseAge: 4320\ntrustLockfile: false\n"
              )]
          end

          it "leaves the repo's lockfile-verification policy untouched" do
            allow(Dependabot.logger).to receive(:info)
            expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
              expect(cmd).not_to include("trust-lockfile")
              ""
            end

            updater.send(:run_pnpm_install)
          end
        end
      end

      context "when the running pnpm predates the strict toggle" do
        before do
          allow(Dependabot::NpmAndYarn::Helpers)
            .to receive(:pnpm_version).and_return(Dependabot::NpmAndYarn::Version.new("10.16.0"))
        end

        it "passes no release-age flags" do
          expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
            expect(cmd).not_to include("--config.minimum-release-age")
            ""
          end.at_least(:once)

          updater.send(:run_pnpm_update_packages)
        end
      end
    end

    # Dependabot turns strict mode off for its `--no-save` update and trusts the lockfile it loads, so pnpm can
    # fall back to a version inside the repo's window and no later command checks it. The repo's own install
    # verifies every entry and rejects such a lockfile.
    context "when the update adds lockfile entries the repo's own release-age gate rejects" do
      let(:project_name) { "pnpm/simple" }
      let(:updater) do
        described_class.new(
          dependency_files: files,
          dependencies: dependencies,
          credentials: credentials,
          repo_contents_path: repo_contents_path,
          security_updates_only: security_updates_only,
          release_age_days: 7
        )
      end
      let(:security_updates_only) { false }
      let(:workspace_settings) { "minimumReleaseAge: 10080\n" }
      let(:files) do
        project_dependency_files(project_name) +
          [Dependabot::DependencyFile.new(name: "pnpm-workspace.yaml", content: workspace_settings)]
      end
      let(:pnpm_version) { "12.10.1" }
      let(:locked_before) { %w(fetch-factory@0.0.1 legacy-young@1.0.0) }
      let(:locked_after) { %w(cooldown-test-child@2.0.0 fetch-factory@0.0.2 legacy-young@1.0.0) }
      let(:pnpm_lock) do
        Dependabot::DependencyFile.new(name: "pnpm-lock.yaml", content: lockfile_with(locked_before))
      end
      # Real pnpm 12.10.1 output: cooldown-test-child@2.0.0 is new, legacy-young@1.0.0 was already locked
      let(:verification_failure) { fixture("pnpm_errors", "pnpm12", "release_age_violation.txt") }
      let(:commands) { [] }
      let(:verify_command) { "install --lockfile-only --config.trust-lockfile=false" }

      def lockfile_with(entries)
        packages = entries.map { |entry| "  #{entry}:\n    resolution: {integrity: sha512-x}\n" }
        "lockfileVersion: '9.0'\n\npackages:\n\n#{packages.join("\n")}"
      end

      before do
        allow(Dependabot::NpmAndYarn::Helpers)
          .to receive(:pnpm_version).and_return(Dependabot::NpmAndYarn::Version.new(pnpm_version))
        # Read before the updater changes into the repo directory
        failure = verification_failure
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
          commands << cmd
          if cmd == verify_command
            if failure
              raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                message: failure,
                error_context: {}
              )
            end
          else
            File.write("pnpm-lock.yaml", lockfile_with(locked_after))
          end
          ""
        end
      end

      it "does not return a lockfile that adds a version inside the window" do
        expect { updated_pnpm_lock_content }.to raise_error(Dependabot::UpdateNotPossible) do |error|
          expect(error.dependencies).to eq([dependency_name])
        end
        expect(commands.last).to eq(verify_command)
      end

      it "logs the entries the update would have added" do
        allow(Dependabot.logger).to receive(:warn)

        expect { updated_pnpm_lock_content }.to raise_error(Dependabot::UpdateNotPossible)
        expect(Dependabot.logger).to have_received(:warn)
          .with(/would add versions published inside the repository's release-age window: cooldown-test-child@2\.0\.0/)
      end

      context "when the repo's own window accepts every entry" do
        let(:verification_failure) { nil }

        it "returns the updated lockfile, verified without trusting it and under the repo's own window" do
          expect(updated_pnpm_lock_content).to eq(lockfile_with(locked_after))
          expect(commands.last).to eq(verify_command)
          expect(commands.last).not_to include("minimum-release-age")
        end
      end

      context "when every rejected entry was already in the lockfile" do
        let(:locked_before) { %w(cooldown-test-child@2.0.0 fetch-factory@0.0.1 legacy-young@1.0.0) }

        it "returns the updated lockfile, since the update added none of them" do
          expect(updated_pnpm_lock_content).to eq(lockfile_with(locked_after))
        end

        context "when pnpm lists only some of the rejected entries" do
          # pnpm prints at most 20 entries and then `…and <n> more`
          let(:verification_failure) do
            fixture("pnpm_errors", "pnpm12", "release_age_violation.txt")
              .sub("  help:", "        …and 1 more\n  help:")
          end

          it "does not return the lockfile, since an unlisted entry may be one the update added" do
            expect { updated_pnpm_lock_content }.to raise_error(Dependabot::UpdateNotPossible)
          end
        end
      end

      context "when pnpm wraps an added entry whose name and version fill a whole line" do
        # Real pnpm 12.10.1 output: the new 72-character entry sits alone on a line, so ` was published at` starts
        # the next one; legacy-young@1.0.0 was already locked
        let(:full_width_entry) { "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmn@1.1.0" }
        let(:locked_after) { [full_width_entry, "fetch-factory@0.0.2", "legacy-young@1.0.0"] }
        let(:verification_failure) { fixture("pnpm_errors", "pnpm12", "release_age_violation_full_width_entry.txt") }

        it "does not return a lockfile that adds a version inside the window" do
          allow(Dependabot.logger).to receive(:warn)

          expect { updated_pnpm_lock_content }.to raise_error(Dependabot::UpdateNotPossible)
          expect(Dependabot.logger).to have_received(:warn).with(/window: #{Regexp.escape(full_width_entry)}\./)
        end
      end

      context "when pnpm reports more rejected entries than Dependabot can read" do
        # Constructed from real pnpm 12.10.1 output: the added entry's lines are removed, so the header still counts
        # 2 entries but only the already locked legacy-young@1.0.0 can be read. It stands in for any entry whose text
        # the parser does not recognise.
        let(:verification_failure) do
          fixture("pnpm_errors", "pnpm12", "release_age_violation.txt")
            .sub(/^ +cooldown-test-child@2\.0\.0 was published at [^\n]*\n[^\n]*\n/, "")
        end

        it "does not return the lockfile, since an unread entry may be one the update added" do
          expect(verification_failure).to include("2 lockfile entries failed verification")
          expect(verification_failure).not_to include("cooldown-test-child")

          expect { updated_pnpm_lock_content }.to raise_error(Dependabot::UpdateNotPossible)
        end
      end

      # The repo sets minimumReleaseAgeIgnoreMissingTime: false, and the registry has no publish time for
      # notime-field@1.0.0, so pnpm reports it as `could not be checked against minimumReleaseAge`
      context "when pnpm could not check an entry against the window" do
        # Real pnpm 12.10.1 output
        let(:verification_failure) { fixture("pnpm_errors", "pnpm12", "release_age_violation_missing_time.txt") }
        let(:locked_after) { %w(cooldown-test-child@2.0.0 fetch-factory@0.0.2 legacy-young@1.0.0 notime-field@1.0.0) }

        context "when the entry was already in the lockfile" do
          let(:locked_before) { %w(fetch-factory@0.0.1 legacy-young@1.0.0 notime-field@1.0.0) }

          it "returns the updated lockfile, since the update did not add it" do
            expect(updated_pnpm_lock_content).to eq(lockfile_with(locked_after))
          end
        end

        context "when the update added the entry" do
          it "does not return the lockfile, and names the entry" do
            allow(Dependabot.logger).to receive(:warn)

            expect { updated_pnpm_lock_content }.to raise_error(Dependabot::UpdateNotPossible)
            expect(Dependabot.logger).to have_received(:warn).with(/window: notime-field@1\.0\.0\./)
          end
        end

        context "when the update also added a version inside the window" do
          # Real pnpm 12.10.1 output: notime-field@1.0.0 could not be checked, young-dep@1.1.0 is too young
          let(:verification_failure) do
            fixture("pnpm_errors", "pnpm12", "release_age_violation_missing_time_and_young.txt")
          end
          let(:locked_before) { %w(fetch-factory@0.0.1 notime-field@1.0.0) }
          let(:locked_after) { %w(fetch-factory@0.0.2 notime-field@1.0.0 young-dep@1.1.0) }

          it "does not return the lockfile, and names only the version the update added" do
            allow(Dependabot.logger).to receive(:warn)

            expect { updated_pnpm_lock_content }.to raise_error(Dependabot::UpdateNotPossible)
            expect(Dependabot.logger).to have_received(:warn).with(/window: young-dep@1\.1\.0\./)
          end
        end
      end

      context "with pnpm 11 output" do
        let(:pnpm_version) { "11.25.0" }
        let(:locked_after) { %w(@types/node@24.19.1 fetch-factory@0.0.2 legacy-young@1.0.0) }
        let(:verification_failure) { fixture("pnpm_errors", "pnpm11", "release_age_violation.txt") }

        it "does not return a lockfile that adds a version inside the window" do
          expect { updated_pnpm_lock_content }.to raise_error(Dependabot::UpdateNotPossible)
        end
      end

      context "when the version inside the window is one being updated" do
        let(:locked_after) { %w(@types/node@24.19.1 fetch-factory@0.0.2 legacy-young@1.0.0) }
        let(:verification_failure) { fixture("pnpm_errors", "pnpm11", "release_age_violation.txt") }
        let(:dependencies) do
          [
            dependency,
            Dependabot::Dependency.new(
              name: "@types/node",
              version: "24.19.1",
              previous_version: "24.0.0",
              requirements: [],
              previous_requirements: [],
              package_manager: "npm_and_yarn"
            )
          ]
        end

        it "names only that one" do
          expect { updated_pnpm_lock_content }.to raise_error(Dependabot::UpdateNotPossible) do |error|
            expect(error.dependencies).to eq(["@types/node"])
          end
        end
      end

      context "when the verification fails for another reason" do
        let(:verification_failure) { fixture("pnpm_errors", "pnpm12", "network_error.txt") }

        it "returns the updated lockfile, as before the verification existed" do
          allow(Dependabot.logger).to receive(:warn)

          expect(updated_pnpm_lock_content).to eq(lockfile_with(locked_after))
          expect(Dependabot.logger).to have_received(:warn).with(/could not verify the updated lockfile/)
        end
      end

      context "with updated pnpm-workspace.yaml content (a catalog update)" do
        let(:intended_workspace) { "minimumReleaseAge: 10080\ncatalog:\n  fetch-factory: ^0.0.2\n" }
        let(:workspace_files) { { "pnpm-workspace.yaml" => intended_workspace } }

        it "does not return a lockfile that adds a version inside the window" do
          expect { updated_pnpm_lock_content }.to raise_error(Dependabot::UpdateNotPossible)
          expect(commands).not_to include(a_string_including("--no-save"))
        end

        # Without strict mode an install records its young picks in minimumReleaseAgeExclude, but Dependabot
        # returns the workspace content it computed, without them, so they must not satisfy the verification.
        context "when pnpm records exclusions for the picks it made" do
          let(:workspace_seen) { [] }

          before do
            failure = verification_failure
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
              commands << cmd
              if cmd == verify_command
                workspace_seen << File.read("pnpm-workspace.yaml")
                raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: failure, error_context: {})
              end
              File.write("pnpm-lock.yaml", lockfile_with(locked_after))
              File.write(
                "pnpm-workspace.yaml",
                "#{File.read('pnpm-workspace.yaml')}minimumReleaseAgeExclude:\n  - cooldown-test-child@2.0.0\n"
              )
              ""
            end
          end

          it "verifies against the workspace content Dependabot returns and leaves that on disk" do
            expect { updated_pnpm_lock_content }.to raise_error(Dependabot::UpdateNotPossible)
            expect(workspace_seen).to eq([intended_workspace])
            expect(File.read(File.join(repo_contents_path, "pnpm-workspace.yaml"))).to eq(intended_workspace)
          end
        end
      end

      context "when other lockfile policies fail too" do
        # The shape pnpm's `violation_breakdown` prints when several policies reject entries: each line is tagged
        let(:verification_failure) do
          "[ERR_PNPM_LOCKFILE_RESOLUTION_VERIFICATION] 2 lockfile entries failed verification:\n  " \
            "cooldown-test-child@2.0.0 [MINIMUM_RELEASE_AGE_VIOLATION] was published at 2026-10-26T01:32:35.582Z, " \
            "within the minimumReleaseAge cutoff (2026-10-22T01:32:40.804Z)\n  " \
            "legacy-young@1.0.0 [TRUST_DOWNGRADE] lost its provenance\n"
        end

        it "still finds the version the update added" do
          allow(Dependabot.logger).to receive(:warn)

          expect { updated_pnpm_lock_content }.to raise_error(Dependabot::UpdateNotPossible)
          expect(Dependabot.logger).to have_received(:warn).with(/window: cooldown-test-child@2\.0\.0\./)
        end

        context "when pnpm lists only entries of the other policies" do
          # pnpm sorts the entries by name@version and prints the first 20, so a release-age entry can be the
          # one left out
          let(:verification_failure) do
            visible = (1..20).map { |i| format("  a-pkg-%<i>02d@1.0.0 [TRUST_DOWNGRADE] lost its provenance", i: i) }
            "[ERR_PNPM_LOCKFILE_RESOLUTION_VERIFICATION] 21 lockfile entries failed verification:\n" \
              "#{visible.join("\n")}\n  …and 1 more\n"
          end

          it "does not return the lockfile, since an unlisted entry may be one the update added" do
            expect { updated_pnpm_lock_content }.to raise_error(Dependabot::UpdateNotPossible)
          end
        end
      end

      context "when only the trust policy rejects entries" do
        let(:verification_failure) do
          visible = (1..20).map { |i| format("  a-pkg-%<i>02d@1.0.0 lost its provenance", i: i) }
          "[ERR_PNPM_TRUST_DOWNGRADE] 21 lockfile entries failed verification:\n#{visible.join("\n")}\n  …and 1 more\n"
        end

        it "returns the updated lockfile, since no entry is inside the window" do
          allow(Dependabot.logger).to receive(:warn)

          expect(updated_pnpm_lock_content).to eq(lockfile_with(locked_after))
        end
      end

      context "when the repo trusts its lockfile and turns strict mode off itself" do
        let(:workspace_settings) do
          "minimumReleaseAge: 10080\nminimumReleaseAgeStrict: false\ntrustLockfile: true\n"
        end

        it "does not verify, since the repo's own update and install would both accept the version" do
          allow(Dependabot.logger).to receive(:info)

          expect(updated_pnpm_lock_content).to eq(lockfile_with(locked_after))
          expect(commands).not_to include(verify_command)
        end
      end

      context "when the repo trusts its lockfile but keeps strict mode" do
        let(:workspace_settings) { "minimumReleaseAge: 10080\ntrustLockfile: true\n" }

        it "verifies, since the repo's own update would refuse the version" do
          allow(Dependabot.logger).to receive(:info)

          expect { updated_pnpm_lock_content }.to raise_error(Dependabot::UpdateNotPossible)
          expect(commands.last).to eq(verify_command)
        end
      end

      context "when pnpm records exclusions during an ordinary update" do
        let(:workspace_seen) { [] }

        before do
          failure = verification_failure
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
            commands << cmd
            if cmd == verify_command
              workspace_seen << File.read("pnpm-workspace.yaml")
              raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: failure, error_context: {})
            end
            File.write("pnpm-lock.yaml", lockfile_with(locked_after))
            File.write("pnpm-workspace.yaml", "#{workspace_settings}minimumReleaseAgeExclude:\n  - x@1.0.0\n")
            ""
          end
        end

        it "verifies against the repo's own pnpm-workspace.yaml" do
          expect { updated_pnpm_lock_content }.to raise_error(Dependabot::UpdateNotPossible)
          expect(workspace_seen).to eq([workspace_settings])
        end
      end

      context "when the update is a security update" do
        let(:security_updates_only) { true }

        it "does not verify, since security updates bypass the window" do
          expect(updated_pnpm_lock_content).to eq(lockfile_with(locked_after))
          expect(commands).not_to include(verify_command)
        end
      end

      context "when the repo sets no minimumReleaseAge of its own" do
        let(:workspace_settings) { "packages: []\n" }

        it "does not verify, since only Dependabot's best-effort cooldown applies" do
          expect(updated_pnpm_lock_content).to eq(lockfile_with(locked_after))
          expect(commands).not_to include(verify_command)
        end
      end

      context "when the running pnpm predates the strict toggle" do
        let(:pnpm_version) { "10.16.0" }

        it "does not verify, since Dependabot does not relax the repo's gate there" do
          expect(updated_pnpm_lock_content).to eq(lockfile_with(locked_after))
          expect(commands).not_to include(a_string_including("trust-lockfile"))
        end
      end
    end

    context "when the running pnpm version gates the release-age gate" do
      let(:updater) do
        described_class.new(
          dependency_files: files,
          dependencies: dependencies,
          credentials: credentials,
          repo_contents_path: repo_contents_path,
          release_age_days: 7
        )
      end

      context "when pnpm is 10.16 (minimumReleaseAge but not the strict toggle)" do
        before do
          allow(Dependabot::NpmAndYarn::Helpers)
            .to receive(:pnpm_version).and_return(Dependabot::NpmAndYarn::Version.new("10.16.0"))
        end

        it "applies minimumReleaseAge without the strict toggle (added in pnpm 11.0)" do
          expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
            expect(cmd).to include("--config.minimum-release-age=10080")
            expect(cmd).not_to include("minimum-release-age-strict")
            ""
          end.at_least(:once)

          updater.send(:run_pnpm_update_packages)
        end
      end

      context "when pnpm predates minimumReleaseAge (< 10.16)" do
        let(:files) do
          project_dependency_files(project_name) +
            [Dependabot::DependencyFile.new(
              name: "pnpm-workspace.yaml",
              content: "minimumReleaseAge: 20160\n"
            )]
        end

        before do
          allow(Dependabot::NpmAndYarn::Helpers)
            .to receive(:pnpm_version).and_return(Dependabot::NpmAndYarn::Version.new("10.15.0"))
        end

        it "warns even when the repo declares a longer native gate that pnpm ignores" do
          allow(Dependabot.logger).to receive(:warn)
          expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
            expect(cmd).not_to include("minimumReleaseAge")
            ""
          end.at_least(:once)

          updater.send(:run_pnpm_update_packages)

          expect(Dependabot.logger).to have_received(:warn).with(/does not support minimumReleaseAge/)
        end
      end

      context "when the pnpm version can't be determined" do
        before do
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:pnpm_version).and_return(nil)
        end

        context "when the probe ran but printed no version" do
          before do
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:pnpm_version!)
              .and_raise(ArgumentError, "Malformed version number string nonsense")
          end

          it "stops with MisconfiguredTooling rather than dropping the cooldown" do
            expect(Dependabot::NpmAndYarn::Helpers).not_to receive(:run_pnpm_command)

            expect { updated_pnpm_lock_content }
              .to raise_error(Dependabot::MisconfiguredTooling, /Malformed version number.*cooldown cannot be applied/)
          end
        end

        context "when the actual probe output is blank" do
          before do
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:pnpm_version!).and_call_original
            allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_call_original
            allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
              .with(a_string_matching(/pnpm(?:@\S+)? -v\z/), any_args).and_return(" \n")
          end

          it "retries and refuses to silently drop the active cooldown" do
            expect(Dependabot::NpmAndYarn::Helpers).not_to receive(:run_pnpm_command)

            expect { updated_pnpm_lock_content }
              .to raise_error(Dependabot::MisconfiguredTooling, /empty version.*cooldown cannot be applied/)
            expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
              .with(a_string_matching(/pnpm(?:@\S+)? -v\z/), any_args).twice
          end
        end

        context "when the probe command itself fails" do
          before do
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:pnpm_version!).and_raise(
              Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                message: "Could not download the pnpm 12.9.1 binary: fetch failed",
                error_context: {}
              )
            )
          end

          it "reports the real error, not a configuration problem" do
            expect { updater.send(:run_pnpm_update_packages) }
              .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, /Could not download the pnpm/)
          end
        end

        context "when the probe fails with a registry error" do
          let(:registry_error) do
            Dependabot::RegistryError.new(404, "The remote server failed to provide the requested resource")
          end

          before do
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:pnpm_version!).and_raise(registry_error)
          end

          it "preserves the original registry failure" do
            expect(Dependabot::NpmAndYarn::Helpers).not_to receive(:run_pnpm_command)

            expect { updated_pnpm_lock_content }.to raise_error(Dependabot::RegistryError) do |error|
              expect(error).to equal(registry_error)
              expect(error.status).to eq(404)
            end
          end
        end

        context "when the version can be read on the second look" do
          before do
            allow(Dependabot::NpmAndYarn::Helpers).to receive(:pnpm_version!)
              .and_return(Dependabot::NpmAndYarn::Version.new("11.0.0"))
          end

          it "uses it and applies the cooldown" do
            expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
              expect(cmd).to include("--config.minimum-release-age=10080")
              ""
            end.at_least(:once)

            updater.send(:run_pnpm_update_packages)
          end
        end
      end

      context "when the pnpm version can't be determined and no cooldown is configured" do
        let(:updater) do
          described_class.new(
            dependency_files: files,
            dependencies: dependencies,
            credentials: credentials,
            repo_contents_path: repo_contents_path
          )
        end

        before do
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:pnpm_version).and_return(nil)
        end

        it "carries on, since there is no cooldown to apply" do
          expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command).and_return("").at_least(:once)

          expect { updater.send(:run_pnpm_update_packages) }.not_to raise_error
        end
      end

      context "when the pnpm version can't be determined on a security update" do
        let(:updater) do
          described_class.new(
            dependency_files: files,
            dependencies: dependencies,
            credentials: credentials,
            repo_contents_path: repo_contents_path,
            security_updates_only: true
          )
        end

        before do
          allow(Dependabot::NpmAndYarn::Helpers).to receive(:pnpm_version).and_return(nil)
        end

        it "still passes minimumReleaseAge=0 so remediation is never blocked" do
          expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
            expect(cmd).to include("--config.minimum-release-age=0")
            ""
          end.at_least(:once)

          updater.send(:run_pnpm_update_packages)
        end
      end

      context "when shared-workspace-lockfile is disabled on pnpm 10.x" do
        let(:files) do
          project_dependency_files(project_name) +
            [Dependabot::DependencyFile.new(
              name: "pnpm-workspace.yaml",
              content: "shared-workspace-lockfile: false\nminimumReleaseAge: 20160\n"
            )]
        end

        before do
          allow(Dependabot::NpmAndYarn::Helpers)
            .to receive(:pnpm_version).and_return(Dependabot::NpmAndYarn::Version.new("10.16.0"))
        end

        it "warns even when the repo declares a longer gate that pnpm 10.x ignores" do
          allow(Dependabot.logger).to receive(:warn)
          expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
            expect(cmd).not_to include("minimumReleaseAge")
            ""
          end.at_least(:once)

          updater.send(:run_pnpm_update_packages)

          expect(Dependabot.logger).to have_received(:warn).with(/shared-workspace-lockfile/)
        end
      end

      context "when .npmrc sets minimum-release-age longer than the cooldown" do
        let(:files) do
          project_dependency_files(project_name) +
            [Dependabot::DependencyFile.new(name: ".npmrc", content: "minimum-release-age=20160\n")]
        end

        context "when pnpm is 11, which ignores non-registry .npmrc settings" do
          before do
            allow(Dependabot::NpmAndYarn::Helpers)
              .to receive(:pnpm_version).and_return(Dependabot::NpmAndYarn::Version.new("11.0.0"))
          end

          it "ignores the .npmrc gate and still applies the cooldown floor" do
            expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
              expect(cmd).to include("--config.minimum-release-age=10080")
              ""
            end.at_least(:once)

            updater.send(:run_pnpm_update_packages)
          end
        end

        context "when pnpm is 10.x, which reads .npmrc" do
          before do
            allow(Dependabot::NpmAndYarn::Helpers)
              .to receive(:pnpm_version).and_return(Dependabot::NpmAndYarn::Version.new("10.16.0"))
          end

          it "respects the longer .npmrc gate and does not inject the shorter cooldown" do
            expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
              expect(cmd).not_to include("--config.minimum-release-age=10080")
              ""
            end.at_least(:once)

            updater.send(:run_pnpm_update_packages)
          end
        end
      end

      context "when pnpm 11 sees minimum-release-age-strict in .npmrc" do
        let(:files) do
          project_dependency_files(project_name) +
            [Dependabot::DependencyFile.new(name: ".npmrc", content: "minimum-release-age-strict=true\n")]
        end

        before do
          allow(Dependabot::NpmAndYarn::Helpers)
            .to receive(:pnpm_version).and_return(Dependabot::NpmAndYarn::Version.new("11.0.0"))
        end

        it "ignores the unsupported .npmrc setting and disables strict CLI enforcement" do
          expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
            expect(cmd).to include("--config.minimum-release-age=10080")
            expect(cmd).to include("--config.minimum-release-age-strict=false")
            ""
          end.at_least(:once)

          updater.send(:run_pnpm_update_packages)
        end
      end

      context "when pnpm is 11.0+ and the repo enables minimumReleaseAgeStrict" do
        before do
          allow(Dependabot::NpmAndYarn::Helpers)
            .to receive(:pnpm_version).and_return(Dependabot::NpmAndYarn::Version.new("11.0.0"))
        end

        context "when the cooldown is longer than the native gate" do
          let(:files) do
            project_dependency_files(project_name) +
              [Dependabot::DependencyFile.new(
                name: "pnpm-workspace.yaml",
                content: "minimumReleaseAge: 4320\nminimumReleaseAgeStrict: true\n"
              )]
          end

          it "disables strict mode for the --no-save CLI override" do
            expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
              expect(cmd).to include("--no-save")
              expect(cmd).to include("--config.minimum-release-age=10080")
              expect(cmd).to include("--config.minimum-release-age-strict=false")
              ""
            end.at_least(:once)

            updater.send(:run_pnpm_update_packages)
          end
        end

        context "when the native gate is longer than the cooldown" do
          let(:files) do
            project_dependency_files(project_name) +
              [Dependabot::DependencyFile.new(
                name: "pnpm-workspace.yaml",
                content: "minimumReleaseAge: 20160\nminimumReleaseAgeStrict: true\n"
              )]
          end

          it "leaves the native age untouched but turns strict off for --no-save" do
            expect(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
              expect(cmd).not_to include("--config.minimum-release-age=")
              expect(cmd).to include("--config.minimum-release-age-strict=false")
              ""
            end.at_least(:once)

            updater.send(:run_pnpm_update_packages)
          end
        end
      end
    end

    context "when security_updates_only is true and pnpm reports a release-age violation" do
      let(:updater) do
        described_class.new(
          dependency_files: files,
          dependencies: dependencies,
          credentials: credentials,
          repo_contents_path: repo_contents_path,
          security_updates_only: true
        )
      end

      it "re-raises rather than retrying, since =0 cannot be the cause" do
        commands = []
        allow(Dependabot::NpmAndYarn::Helpers).to receive(:run_pnpm_command) do |cmd, **|
          commands << cmd
          raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
            message: "[ERR_PNPM_MINIMUM_RELEASE_AGE_VIOLATION] 1 lockfile entries failed verification",
            error_context: {}
          )
        end

        expect { updated_pnpm_lock_content }.to raise_error(StandardError)

        updates = commands.select { |cmd| cmd.include?("--no-save") }
        expect(updates.length).to eq(1)
        expect(updates.first).to include("--config.minimum-release-age=0")
      end
    end
  end
end
