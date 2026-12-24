# typed: false
# frozen_string_literal: true

# Sorbet cannot resolve child-context-only files fixtures or instance calls in loop- and its-generated examples.

require "spec_helper"
require "dependabot/bun"

RSpec.describe Dependabot::Bun::FileUpdater do
  let(:repo_contents_path) { nil }
  let(:tmp_path) { Dependabot::Utils::BUMP_TMP_DIR_PATH }
  let(:source) { nil }
  let(:previous_requirements) do
    [{
      file: "package.json",
      requirement: "^0.0.1",
      groups: ["dependencies"],
      source: source
    }]
  end
  let(:requirements) do
    [{
      file: "package.json",
      requirement: "^0.0.2",
      groups: ["dependencies"],
      source: nil
    }]
  end
  let(:previous_version) { "0.0.1" }
  let(:version) { "0.0.2" }
  let(:dependency_name) { "fetch-factory" }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: version,
      previous_version: previous_version,
      requirements: requirements,
      previous_requirements: previous_requirements,
      package_manager: "bun"
    )
  end
  let(:credentials) do
    [Dependabot::Credential.new(
      {
        "type" => "git_source",
        "host" => "github.com"
      }
    )]
  end
  let(:dependencies) { [dependency] }
  let(:updater) do
    described_class.new(
      dependency_files: files,
      dependencies: dependencies,
      credentials: credentials,
      repo_contents_path: repo_contents_path
    )
  end

  before do
    FileUtils.mkdir_p(tmp_path)
  end

  describe "#updated_dependency_files" do
    subject(:updated_files) { updater.updated_dependency_files }

    let(:updated_package_json) { updated_files.find { |f| f.name == "package.json" } }
    let(:updated_bun_lock) { updated_files.find { |f| f.name == "bun.lock" } }

    context "without a lockfile" do
      let(:files) { project_dependency_files("javascript/simple_manifest") }

      its(:length) { is_expected.to eq(1) }

      context "when nothing has changed" do
        let(:requirements) { previous_requirements }

        specify { expect { updated_files }.to raise_error(/No files/) }
      end
    end

    # Real bun output for failures that need a change in the repository or its registry access.
    context "when bun fails while updating the lockfile" do
      let(:files) { project_dependency_files("bun/simple_v2") }
      let(:repo_contents_path) { build_tmp_repo("bun/simple_v2", path: "projects") }
      let(:dependency_name) { "etag" }
      let(:version) { "1.8.1" }
      let(:previous_version) { "1.0.1" }
      let(:previous_requirements) do
        [{ file: "package.json", requirement: "1.0.1", groups: ["dependencies"], source: nil }]
      end
      let(:requirements) do
        [{ file: "package.json", requirement: "1.8.1", groups: ["dependencies"], source: nil }]
      end

      let(:error_message) { fixture("bun_errors", "#{scenario}.txt") }

      before do
        allow(Dependabot::Bun::Helpers).to receive(:run_bun_command).and_raise(
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: error_message, error_context: {})
        )
      end

      {
        "download_forbidden" => [Dependabot::PrivateSourceAuthenticationFailure, "https://npm.example.com"],
        "request_unauthorized" => [Dependabot::PrivateSourceAuthenticationFailure, "https://npm.pkg.example.com"],
        "download_not_found" => [Dependabot::DependencyNotFound, "@types/express"],
        "workspace_not_on_disk" => [Dependabot::DependencyFileNotResolvable, "@example/closed"],
        "root_workspace_outside_repo" => [Dependabot::DependencyFileNotResolvable, "../deps/live_toast"],
        "workspace_not_found" => [Dependabot::DependencyFileNotResolvable, "packages/example-app/example"]
      }.each do |name, (error_class, detail)|
        context "with #{name}" do
          let(:scenario) { name }

          it "raises #{error_class} naming #{detail}" do
            expect { updated_files }.to raise_error(error_class) do |raised|
              expect(raised.message).to include(detail)
            end
          end
        end
      end

      {
        "download_unsupported_then_forbidden" => "https://npm.example.com",
        "request_unsupported_then_unauthorized" => "https://npm.pkg.example.com",
        "download_forbidden_custom_port" => "https://npm.example.com:8443"
      }.each do |name, source|
        context "with #{name}" do
          let(:scenario) { name }

          it "reports the registry #{source} exactly, skipping failures it does not classify" do
            expect { updated_files }.to raise_error(Dependabot::PrivateSourceAuthenticationFailure) do |raised|
              expect(raised.source).to eq(source)
            end
          end
        end
      end

      context "with a security scanner failure that mentions a 403" do
        let(:scenario) { "security_scanner_forbidden" }

        it "is not mistaken for a registry failure and is re-raised unchanged" do
          expect { updated_files }.to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed) do |raised|
            expect(raised.message).to include("Security scanner failed")
          end
        end
      end

      context "with an error the updater does not recognize" do
        let(:error_message) { "error: something new" }

        it "re-raises the original error" do
          expect { updated_files }.to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, /something new/)
        end
      end
    end

    %w(simple_v2 simple_v3).each do |project|
      context "with a Bun 1.4 #{project} lockfile" do
        let(:files) { project_dependency_files("bun/#{project}") }
        let(:repo_contents_path) { build_tmp_repo("bun/#{project}", path: "projects") }
        let(:dependency_name) { "etag" }
        let(:previous_version) { "1.0.1" }
        let(:version) { "1.8.1" }
        let(:previous_requirements) do
          [{
            file: "package.json",
            requirement: "1.0.1",
            groups: ["dependencies"],
            source: nil
          }]
        end
        let(:requirements) do
          [{
            file: "package.json",
            requirement: version,
            groups: ["dependencies"],
            source: nil
          }]
        end
        let(:original_lock) { YAML.safe_load(files.find { |file| file.name == "bun.lock" }.content) }
        let(:updated_lock) { YAML.safe_load(updated_bun_lock.content) }

        it "updates the dependency without downgrading the lockfile or changing unrelated packages" do
          expect(updated_files.map(&:name)).to match_array(%w(package.json bun.lock))
          expect(updated_lock["lockfileVersion"]).to eq(original_lock["lockfileVersion"])
          expect(updated_lock["configVersion"]).to eq(original_lock["configVersion"])
          expect(updated_lock["overrides"]).to eq(original_lock["overrides"])
          expect(updated_lock["packages"]["etag"].first).to eq("etag@1.8.1")
          expect(updated_lock["packages"].except("etag"))
            .to include(original_lock["packages"].except("etag"))
          expect(JSON.parse(updated_package_json.content)).to include(
            "packageManager" => "bun@1.4.2",
            "dependencies" => JSON.parse(files.find { |file| file.name == "package.json" }.content)
                                  .fetch("dependencies").merge("etag" => "1.8.1")
          )
        end

        context "with a security update" do
          let(:advisory) do
            Dependabot::SecurityAdvisory.new(
              dependency_name: "etag",
              package_manager: "bun",
              vulnerable_versions: ["<=1.2.0"]
            )
          end
          let(:parsed_dependency) do
            Dependabot::Bun::FileParser.new(
              dependency_files: files,
              source: nil,
              credentials: credentials
            ).parse.find { |dep| dep.name == "etag" }
          end
          let(:checker) do
            Dependabot::Bun::UpdateChecker.new(
              dependency: parsed_dependency,
              dependency_files: files,
              credentials: credentials,
              security_advisories: [advisory]
            )
          end
          let(:dependencies) { checker.updated_dependencies(requirements_to_unlock: :own) }

          before do
            stub_request(:get, "https://registry.npmjs.org/etag")
              .to_return(status: 200, body: fixture("npm_responses", "etag.json"))
            stub_request(:head, "https://registry.npmjs.org/etag/-/etag-1.2.1.tgz")
              .to_return(status: 200)
            stub_request(:head, "https://registry.npmjs.org/etag/-/etag-1.7.0.tgz")
              .to_return(status: 200)
          end

          it "applies the lowest safe version and preserves the lockfile format and scoped overrides" do
            expect(checker).to be_vulnerable
            expect(dependencies).to contain_exactly(have_attributes(name: "etag", version: "1.2.1"))
            expect(updated_lock["lockfileVersion"]).to eq(original_lock["lockfileVersion"])
            expect(updated_lock["configVersion"]).to eq(original_lock["configVersion"])
            expect(updated_lock["overrides"]).to eq(original_lock["overrides"])
            expect(updated_lock["packages"]["etag"].first).to eq("etag@1.2.1")
            expect(updated_lock["packages"].except("etag"))
              .to include(original_lock["packages"].except("etag"))
            expect(JSON.parse(updated_package_json.content)["dependencies"]["etag"]).to eq("1.2.1")
            expect(advisory.vulnerable?(Dependabot::Bun::Version.new(dependencies.first.version))).to be(false)
          end
        end
      end
    end

    %w(workspace_dependency_not_at_root workspace_dependency_not_at_root_v1
       workspace_dependency_not_at_root_v3).each do |project|
      context "with a dependency only declared in a nested workspace package.json (#{project})" do
        let(:files) { project_dependency_files("bun/#{project}") }
        let(:repo_contents_path) { build_tmp_repo("bun/#{project}", path: "projects") }
        let(:dependency_name) { "etag" }
        let(:previous_version) { "1.0.1" }
        let(:version) { "1.8.1" }
        let(:previous_requirements) do
          [{
            file: "packages/app/package.json",
            requirement: "^1.0.0",
            groups: ["devDependencies"],
            source: nil
          }]
        end
        let(:requirements) { previous_requirements }

        it "updates the dependency instead of silently dropping it" do
          expect(updated_files.map(&:name)).to contain_exactly("bun.lock")
          updated_lock = YAML.safe_load(updated_bun_lock.content)
          expect(updated_lock["packages"]["etag"].first).to eq("etag@1.8.1")
        end

        it "preserves the lockfile version" do
          original_lock = YAML.safe_load(files.find { |file| file.name == "bun.lock" }.content)
          updated_lock = YAML.safe_load(updated_bun_lock.content)
          expect(updated_lock["lockfileVersion"]).to eq(original_lock["lockfileVersion"])
        end

        it "scopes the install to the workspace that declares the dependency" do
          allow(Dependabot::Bun::Helpers).to receive(:run_bun_command).and_call_original

          updated_files

          # Without --filter, bun install would add the dependency to the
          # root package.json instead, and the final full install would then
          # revert it as an orphaned entry, silently dropping the update.
          expect(Dependabot::Bun::Helpers).to have_received(:run_bun_command).with(
            ["install", "etag@1.8.1", "--filter", "./packages/app", "--save-text-lockfile", "--ignore-scripts"],
            fingerprint: "install <dependency_updates> --save-text-lockfile --ignore-scripts"
          )
        end

        it "does not add the dependency to the root package.json" do
          expect(updated_files.map(&:name)).not_to include("package.json")
        end
      end
    end

    context "when the job directory is a member of a parent Bun workspace" do
      let(:project) { "bun/multi_workspace_dependency_not_at_root" }
      let(:repo_contents_path) { build_tmp_repo(project) }
      let(:files) do
        source = Dependabot::Source.new(provider: "github", repo: "example/project", directory: "/packages/app")
        fetcher = Dependabot::Bun::FileFetcher.new(
          source: source, credentials: credentials, repo_contents_path: repo_contents_path
        )
        allow(fetcher).to receive(:clone_repo_contents).and_return(repo_contents_path)
        fetcher.files
      end
      let(:dependency_name) { "etag" }
      let(:previous_version) { "1.0.1" }
      let(:version) { "1.8.1" }
      let(:previous_requirements) do
        [{ file: "package.json", requirement: "^1.0.0", groups: ["devDependencies"], source: nil }]
      end
      let(:requirements) do
        [{ file: "package.json", requirement: "^1.8.1", groups: ["devDependencies"], source: nil }]
      end

      it "includes the shared lockfile in the PR alongside the member manifest" do
        pr_files = updated_files.reject(&:support_file?)
        expect(pr_files.map(&:path)).to contain_exactly("/packages/app/package.json", "/bun.lock")
        expect(JSON.parse(updated_package_json.content).dig("devDependencies", "etag")).to eq("^1.8.1")

        lock = YAML.safe_load(pr_files.find { |file| file.path == "/bun.lock" }.content)
        expect(lock.dig("workspaces", "packages/app", "devDependencies", "etag")).to eq("^1.8.1")
        expect(lock.dig("packages", "etag").first).to eq("etag@1.8.1")
        expect(lock.dig("packages", "is-number").first).to eq("is-number@2.0.0")
      end
    end

    context "with a dependency only declared in a path dependency outside the lockfile's root" do
      let(:project) { "bun/path_dependency_outside_lockfile_root" }
      let(:files) do
        remote_package_json = Dependabot::DependencyFile.new(
          name: "../remote/package.json",
          content: fixture("projects", project, "remote", "package.json"),
          directory: "/app"
        )
        [*project_dependency_files(project, directory: "/app"), remote_package_json]
      end
      let(:repo_contents_path) { build_tmp_repo(project, path: "projects") }
      let(:dependency_name) { "etag" }
      let(:previous_version) { "1.0.1" }
      let(:version) { "1.8.1" }
      let(:previous_requirements) do
        [{ file: "../remote/package.json", requirement: "^1.0.0", groups: ["dependencies"], source: nil }]
      end
      let(:requirements) { previous_requirements }

      before { allow(Dependabot::Bun::Helpers).to receive(:run_bun_command).and_call_original }

      it "raises a resolvability error instead of installing the dependency in the job's package.json" do
        expect { updated_files }.to raise_error(
          Dependabot::DependencyFileNotResolvable,
          %r{etag is only declared in /remote/package\.json, which is outside the workspace root of /app/bun\.lock}
        )
        expect(Dependabot::Bun::Helpers).not_to have_received(:run_bun_command)
      end

      context "when the requirement changes" do
        let(:requirements) do
          [{ file: "../remote/package.json", requirement: "^1.8.1", groups: ["dependencies"], source: nil }]
        end

        it "raises a resolvability error" do
          expect { updated_files }.to raise_error(Dependabot::DependencyFileNotResolvable)
          expect(Dependabot::Bun::Helpers).not_to have_received(:run_bun_command)
        end
      end
    end

    context "with dependencies only declared in two different nested workspace packages" do
      let(:files) { project_dependency_files("bun/multi_workspace_dependency_not_at_root") }
      let(:repo_contents_path) { build_tmp_repo("bun/multi_workspace_dependency_not_at_root", path: "projects") }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "etag",
            version: "1.8.1",
            previous_version: "1.0.1",
            requirements: [{
              file: "packages/app/package.json",
              requirement: "^1.0.0",
              groups: ["devDependencies"],
              source: nil
            }],
            previous_requirements: [{
              file: "packages/app/package.json",
              requirement: "^1.0.0",
              groups: ["devDependencies"],
              source: nil
            }],
            package_manager: "bun"
          ),
          Dependabot::Dependency.new(
            name: "is-number",
            version: "2.1.0",
            previous_version: "2.0.0",
            requirements: [{
              file: "packages/other/package.json",
              requirement: "^2.0.0",
              groups: ["dependencies"],
              source: nil
            }],
            previous_requirements: [{
              file: "packages/other/package.json",
              requirement: "^2.0.0",
              groups: ["dependencies"],
              source: nil
            }],
            package_manager: "bun"
          )
        ]
      end

      it "updates both dependencies, so a later workspace install can't silently discard an earlier one" do
        expect(updated_files.map(&:name)).to contain_exactly("bun.lock")
        updated_lock = YAML.safe_load(updated_bun_lock.content)
        expect(updated_lock["packages"]["etag"].first).to eq("etag@1.8.1")
        expect(updated_lock["packages"]["is-number"].first).to eq("is-number@2.1.0")
      end

      it "issues a separately filtered install command for each workspace" do
        allow(Dependabot::Bun::Helpers).to receive(:run_bun_command).and_call_original

        updated_files

        expect(Dependabot::Bun::Helpers).to have_received(:run_bun_command).with(
          ["install", "etag@1.8.1", "--filter", "./packages/app", "--save-text-lockfile", "--ignore-scripts"],
          fingerprint: "install <dependency_updates> --save-text-lockfile --ignore-scripts"
        )
        expect(Dependabot::Bun::Helpers).to have_received(:run_bun_command).with(
          ["install", "is-number@2.1.0", "--filter", "./packages/other", "--save-text-lockfile", "--ignore-scripts"],
          fingerprint: "install <dependency_updates> --save-text-lockfile --ignore-scripts"
        )
      end
    end

    context "with the same dependency declared in two different workspace packages" do
      let(:files) { project_dependency_files("bun/shared_workspace_dependency") }
      let(:repo_contents_path) { build_tmp_repo("bun/shared_workspace_dependency", path: "projects") }
      let(:dependency_name) { "etag" }
      let(:previous_version) { "1.0.1" }
      let(:version) { "1.8.1" }
      let(:previous_requirements) do
        [
          {
            file: "packages/a/package.json",
            requirement: "^1.0.0",
            groups: ["devDependencies"],
            source: nil
          },
          {
            file: "packages/b/package.json",
            requirement: "^1.0.0",
            groups: ["devDependencies"],
            source: nil
          }
        ]
      end
      let(:requirements) { previous_requirements }

      it "updates the dependency's locked resolution for both workspaces" do
        expect(updated_files.map(&:name)).to contain_exactly("bun.lock")
        updated_lock = YAML.safe_load(updated_bun_lock.content)
        expect(updated_lock["packages"]["etag"].first).to eq("etag@1.8.1")
      end

      it "issues a separately filtered install command for each declaring workspace" do
        allow(Dependabot::Bun::Helpers).to receive(:run_bun_command).and_call_original

        updated_files

        # Bun merges same-name declarations into one Dependency, so without
        # an install command per declaring workspace, only the first
        # workspace would actually get updated.
        expect(Dependabot::Bun::Helpers).to have_received(:run_bun_command).with(
          ["install", "etag@1.8.1", "--filter", "./packages/a", "--save-text-lockfile", "--ignore-scripts"],
          fingerprint: "install <dependency_updates> --save-text-lockfile --ignore-scripts"
        )
        expect(Dependabot::Bun::Helpers).to have_received(:run_bun_command).with(
          ["install", "etag@1.8.1", "--filter", "./packages/b", "--save-text-lockfile", "--ignore-scripts"],
          fingerprint: "install <dependency_updates> --save-text-lockfile --ignore-scripts"
        )
      end
    end

    context "with a dependency declared only in a workspace package.json missing a \"name\"" do
      let(:files) { project_dependency_files("bun/unnamed_workspace_dependency") }
      let(:repo_contents_path) { build_tmp_repo("bun/unnamed_workspace_dependency", path: "projects") }
      let(:dependency_name) { "etag" }
      let(:previous_version) { "1.0.1" }
      let(:version) { "1.8.1" }
      let(:previous_requirements) do
        [{
          file: "packages/app/package.json",
          requirement: "^1.0.0",
          groups: ["devDependencies"],
          source: nil
        }]
      end
      let(:requirements) { previous_requirements }

      it "fails explicitly instead of silently falling back to an unfiltered root install" do
        # Unreachable in practice: Bun refuses to run any command against a
        # repo with an unnamed workspace. Kept as a defensive guard.
        expect { updated_files }.to raise_error(Dependabot::DependencyFileNotParseable, /must declare a "name"/)
      end
    end

    context "with a workspace package named using a glob metacharacter" do
      let(:files) { project_dependency_files("bun/glob_metacharacter_workspace_name") }
      let(:repo_contents_path) { build_tmp_repo("bun/glob_metacharacter_workspace_name", path: "projects") }
      let(:dependency_name) { "etag" }
      let(:previous_version) { "1.0.1" }
      let(:version) { "1.8.1" }
      let(:previous_requirements) do
        [{
          file: "packages/app-star/package.json",
          requirement: "^1.0.0",
          groups: ["devDependencies"],
          source: nil
        }]
      end
      let(:requirements) { previous_requirements }

      it "scopes the install by path instead of the package's glob-like name" do
        allow(Dependabot::Bun::Helpers).to receive(:run_bun_command).and_call_original

        begin
          updated_files
        rescue Dependabot::Bun::FileUpdater::NoChangeError
          # Bun can non-deterministically revert an already-applied bump for
          # small fixtures; not what's under test here.
        end

        # Name is "app*". Passed directly to --filter, Bun would treat it as
        # a glob and also match "app-plain".
        expect(Dependabot::Bun::Helpers).to have_received(:run_bun_command).with(
          ["install", "etag@1.8.1", "--filter", "./packages/app-star", "--save-text-lockfile", "--ignore-scripts"],
          fingerprint: "install <dependency_updates> --save-text-lockfile --ignore-scripts"
        )
        expect(Dependabot::Bun::Helpers).not_to have_received(:run_bun_command).with(
          array_including("--filter", "./packages/app-plain"), any_args
        )
      end
    end

    context "with a workspace directory path containing a space" do
      let(:files) { project_dependency_files("bun/workspace_path_with_space") }
      let(:repo_contents_path) { build_tmp_repo("bun/workspace_path_with_space", path: "projects") }
      let(:dependency_name) { "etag" }
      let(:previous_version) { "1.0.1" }
      let(:version) { "1.8.1" }
      let(:previous_requirements) do
        [{
          file: "packages/my app/package.json",
          requirement: "^1.0.0",
          groups: ["devDependencies"],
          source: nil
        }]
      end
      let(:requirements) { previous_requirements }

      it "passes the filter path as a single argument instead of splitting on the space" do
        allow(Dependabot::Bun::Helpers).to receive(:run_bun_command).and_call_original

        begin
          updated_files
        rescue Dependabot::Bun::FileUpdater::NoChangeError
          # Bun can non-deterministically revert an already-applied bump for
          # small fixtures; not what's under test here.
        end

        # A single interpolated string would be whitespace-split before
        # shelling out, breaking "packages/my app" into two arguments.
        expect(Dependabot::Bun::Helpers).to have_received(:run_bun_command).with(
          ["install", "etag@1.8.1", "--filter", "./packages/my app", "--save-text-lockfile", "--ignore-scripts"],
          fingerprint: "install <dependency_updates> --save-text-lockfile --ignore-scripts"
        )
      end
    end

    %w(simple_v0 simple_v1).each do |project|
      context "with a #{project} lockfile" do
        let(:files) { project_dependency_files("bun/#{project}") }
        let(:repo_contents_path) { build_tmp_repo("bun/#{project}", path: "projects") }

        it "continues to update dependencies in older lockfiles" do
          parsed_dependencies = Dependabot::Bun::FileParser.new(
            dependency_files: [updated_bun_lock, updated_package_json],
            source: nil,
            credentials: credentials
          ).parse

          expect(parsed_dependencies.find { |dep| dep.name == "fetch-factory" }.version).to eq("0.0.2")
          expect(parsed_dependencies.find { |dep| dep.name == "etag" }.version).to eq("1.8.1")
          expect(JSON.parse(updated_package_json.content)["dependencies"]["fetch-factory"]).to eq("^0.0.2")
        end
      end
    end

    context "with multiple dependencies" do
      let(:files) { project_dependency_files("javascript/multiple_updates") }
      let(:repo_contents_path) { build_tmp_repo("javascript/multiple_updates", path: "projects") }

      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "etag",
            version: "1.8.1",
            previous_version: "1.0.1",
            requirements: [{
              file: "package.json",
              requirement: "^1.8.1",
              groups: ["dependencies"],
              source: nil
            }],
            previous_requirements: [{
              file: "package.json",
              requirement: "^1.0.1",
              groups: ["dependencies"],
              source: nil
            }],
            package_manager: "bun"
          ),
          Dependabot::Dependency.new(
            name: "is-number",
            version: "4.0.0",
            previous_version: "2.0.0",
            requirements: [{
              file: "package.json",
              requirement: "^4.0.0",
              groups: ["dependencies"],
              source: nil
            }],
            previous_requirements: [{
              file: "package.json",
              requirement: "^2.0.0",
              groups: ["dependencies"],
              source: nil
            }],
            package_manager: "bun"
          )
        ]
      end

      it "updates both dependencies" do
        parsed_package = JSON.parse(updated_package_json.content)
        expect(parsed_package["dependencies"]["is-number"])
          .to eq("^4.0.0")
        expect(parsed_package["dependencies"]["etag"])
          .to eq("^1.8.1")
      end

      context "when dealing with lockfile only update" do
        let(:dependencies) do
          [
            Dependabot::Dependency.new(
              name: "etag",
              version: "1.2.0",
              previous_version: "1.0.1",
              requirements: [{
                file: "package.json",
                requirement: "^1.0.1",
                groups: ["dependencies"],
                source: nil
              }],
              previous_requirements: [{
                file: "package.json",
                requirement: "^1.0.1",
                groups: ["dependencies"],
                source: nil
              }],
              package_manager: "bun"
            ),
            Dependabot::Dependency.new(
              name: "is-number",
              version: "2.1.0",
              previous_version: "2.0.0",
              requirements: [{
                file: "package.json",
                requirement: "^2.0.0",
                groups: ["dependencies"],
                source: nil
              }],
              previous_requirements: [{
                file: "package.json",
                requirement: "^2.0.0",
                groups: ["dependencies"],
                source: nil
              }],
              package_manager: "bun"
            )
          ]
        end

        it "updates both dependencies" do
          expect(updated_files.map(&:name))
            .to match_array(%w(bun.lock))

          expect(updated_bun_lock.content)
            .to include("is-number@2.1.0")
          expect(updated_bun_lock.content)
            .to include("etag@1.2.0")
        end

        it "runs bun install commands with --ignore-scripts" do
          allow(Dependabot::Bun::Helpers).to receive(:run_bun_command).and_call_original

          updated_files

          expect(Dependabot::Bun::Helpers).to have_received(:run_bun_command).with(
            start_with("install").and(end_with("--save-text-lockfile", "--ignore-scripts")),
            fingerprint: "install <dependency_updates> --save-text-lockfile --ignore-scripts"
          )
          expect(Dependabot::Bun::Helpers).to have_received(:run_bun_command).with(
            "install --save-text-lockfile --ignore-scripts"
          )
        end
      end
    end

    context "with a git dependency" do
      let(:dependency_name) { "is-number" }
      let(:requirements) do
        [{
          requirement: req,
          file: "package.json",
          groups: ["devDependencies"],
          source: {
            type: "git",
            url: "https://github.com/jonschlinkert/is-number",
            branch: nil,
            ref: ref
          }
        }]
      end
      let(:previous_requirements) do
        [{
          requirement: old_req,
          file: "package.json",
          groups: ["devDependencies"],
          source: {
            type: "git",
            url: "https://github.com/jonschlinkert/is-number",
            branch: nil,
            ref: old_ref
          }
        }]
      end
      let(:previous_version) { "d5ac0584ee9ae7bd9288220a39780f155b9ad4c8" }
      let(:version) { "0c6b15a88bc10cd47f67a09506399dfc9ddc075d" }

      context "without a requirement or reference" do
        let(:req) { nil }
        let(:ref) { "master" }
        let(:old_req) { nil }
        let(:old_ref) { "master" }

        let(:files) { project_dependency_files("bun/github_dependency_no_ref") }
        let(:repo_contents_path) { build_tmp_repo("bun/github_dependency_no_ref", path: "projects") }

        it "only updates the lockfile" do
          expect(updated_files.map(&:name))
            .to match_array(%w(bun.lock))
        end

        it "correctly update the lockfiles" do
          expect(updated_bun_lock.content)
            .to include("is-number@github:jonschlinkert/is-number#98e8ff1")
        end
      end
    end

    context "with catalog dependencies" do
      let(:files) { project_dependency_files("bun/#{project}") }
      let(:repo_contents_path) { build_tmp_repo("bun/#{project}", path: "projects") }
      let(:original_package_json) { JSON.parse(files.find { |file| file.name == "package.json" }.content) }
      let(:updated_manifest) { JSON.parse(updated_package_json.content) }
      let(:updated_lock) { YAML.safe_load(updated_bun_lock.content) }
      let(:previous_requirements) do
        [{
          file: "package.json",
          requirement: previous_requirement,
          groups: ["dependencies"],
          source: nil,
          metadata: { catalog: catalog }
        }]
      end
      let(:requirements) do
        [{
          file: "package.json",
          requirement: requirement,
          groups: ["dependencies"],
          source: nil,
          metadata: { catalog: catalog }
        }]
      end

      context "when updating the default catalog under workspaces" do
        let(:project) { "catalog_workspace" }
        let(:dependency_name) { "is-number" }
        let(:catalog) { "default" }
        let(:previous_version) { "6.0.0" }
        let(:version) { "7.0.0" }
        let(:previous_requirement) { "^6.0.0" }
        let(:requirement) { "^7.0.0" }

        it "updates the catalog entry and the lockfile" do
          expect(updated_files.map(&:name)).to match_array(%w(package.json bun.lock))
          expect(updated_manifest).to eq(
            original_package_json.merge(
              "workspaces" => original_package_json["workspaces"].merge(
                "catalog" => { "is-number" => "^7.0.0" }
              )
            )
          )
          expect(updated_lock["catalog"]).to eq("is-number" => "^7.0.0")
          expect(updated_lock["catalogs"]).to eq("testing" => { "etag" => "1.0.1" })
          expect(updated_lock["packages"]["is-number"].first).to eq("is-number@7.0.0")
          expect(updated_lock["workspaces"]["packages/app"]["dependencies"]).to eq("is-number" => "catalog:")
        end
      end

      context "when updating a named catalog under workspaces" do
        let(:project) { "catalog_workspace" }
        let(:dependency_name) { "etag" }
        let(:catalog) { "testing" }
        let(:previous_version) { "1.0.1" }
        let(:version) { "1.8.1" }
        let(:previous_requirement) { "1.0.1" }
        let(:requirement) { "1.8.1" }

        it "updates the catalog entry and the lockfile" do
          expect(updated_manifest["workspaces"]["catalogs"]).to eq("testing" => { "etag" => "1.8.1" })
          expect(updated_manifest["workspaces"]["catalog"]).to eq(original_package_json["workspaces"]["catalog"])
          expect(updated_lock["catalogs"]).to eq("testing" => { "etag" => "1.8.1" })
          expect(updated_lock["packages"]["etag"].first).to eq("etag@1.8.1")
        end
      end

      context "when updating a root catalog" do
        let(:project) { "catalog_top_level" }
        let(:dependency_name) { "is-number" }
        let(:catalog) { "default" }
        let(:previous_version) { "6.0.0" }
        let(:version) { "7.0.0" }
        let(:previous_requirement) { "6.0.0" }
        let(:requirement) { "7.0.0" }

        it "updates the catalog entry and the lockfile" do
          expect(updated_manifest).to eq(original_package_json.merge("catalog" => { "is-number" => "7.0.0" }))
          expect(updated_lock["catalog"]).to eq("is-number" => "7.0.0")
          expect(updated_lock["packages"]["is-number"].first).to eq("is-number@7.0.0")
        end
      end

      context "when updating catalogs.default" do
        let(:project) { "catalog_named" }
        let(:dependency_name) { "is-number" }
        let(:catalog) { "default" }
        let(:previous_version) { "6.0.0" }
        let(:version) { "7.0.0" }
        let(:previous_requirement) { "^6.0.0" }
        let(:requirement) { "^7.0.0" }

        it "updates the catalog entry and the lockfile" do
          expect(updated_manifest["workspaces"]["catalogs"]).to eq(
            original_package_json["workspaces"]["catalogs"].merge("default" => { "is-number" => "^7.0.0" })
          )
          expect(updated_lock["catalogs"]["default"]).to eq("is-number" => "^7.0.0")
          expect(updated_lock["packages"]["is-number"].first).to eq("is-number@7.0.0")
        end
      end

      context "when workspaces catalogs shadow identical root catalogs" do
        let(:project) { "catalog_root_shadowed" }

        context "with the default catalog" do
          let(:dependency_name) { "is-number" }
          let(:catalog) { "default" }
          let(:previous_version) { "6.0.0" }
          let(:version) { "7.0.0" }
          let(:previous_requirement) { "^6.0.0" }
          let(:requirement) { "^7.0.0" }

          it "updates only the workspaces catalog, which Bun reads" do
            expect(updated_manifest).to eq(
              original_package_json.merge(
                "workspaces" => original_package_json["workspaces"].merge(
                  "catalog" => { "is-number" => "^7.0.0" }
                )
              )
            )
            expect(updated_lock["catalog"]).to eq("is-number" => "^7.0.0")
          end
        end

        context "with a named catalog" do
          let(:dependency_name) { "etag" }
          let(:catalog) { "testing" }
          let(:previous_version) { "1.0.1" }
          let(:version) { "1.8.1" }
          let(:previous_requirement) { "1.0.1" }
          let(:requirement) { "1.8.1" }

          it "updates only the workspaces catalog, which Bun reads" do
            expect(updated_manifest).to eq(
              original_package_json.merge(
                "workspaces" => original_package_json["workspaces"].merge(
                  "catalogs" => { "testing" => { "etag" => "1.8.1" } }
                )
              )
            )
            expect(updated_lock["catalogs"]).to eq("testing" => { "etag" => "1.8.1" })
          end
        end
      end

      context "when a package is in two named catalogs" do
        let(:project) { "catalog_named" }
        let(:dependency_name) { "etag" }
        let(:previous_version) { "1.7.0" }
        let(:version) { "1.8.1" }
        let(:previous_requirements) do
          %w(legacy current).zip(%w(1.0.1 1.7.0)).map do |catalog, requirement|
            { file: "package.json", requirement: requirement, groups: ["dependencies"], source: nil,
              metadata: { catalog: catalog } }
          end
        end
        let(:requirements) do
          %w(legacy current).zip(%w(1.0.1 1.8.1)).map do |catalog, requirement|
            { file: "package.json", requirement: requirement, groups: ["dependencies"], source: nil,
              metadata: { catalog: catalog } }
          end
        end

        it "updates only the catalog whose requirement changed" do
          expect(updated_manifest["workspaces"]["catalogs"]).to eq(
            "default" => { "is-number" => "^6.0.0" },
            "legacy" => { "etag" => "1.0.1" },
            "current" => { "etag" => "1.8.1" }
          )
          expect(updated_lock["catalogs"]["legacy"]).to eq("etag" => "1.0.1")
          expect(updated_lock["catalogs"]["current"]).to eq("etag" => "1.8.1")
        end
      end
    end

    context "when a wildcard is specified" do
      let(:files) { project_dependency_files("bun/wildcard") }
      let(:repo_contents_path) { build_tmp_repo("bun/wildcard", path: "projects") }

      let(:version) { "0.2.0" }
      let(:requirements) do
        [{
          file: "package.json",
          requirement: "*",
          groups: ["dependencies"],
          source: nil
        }]
      end
      let(:previous_requirements) { requirements }

      it "only updates the lockfiles" do
        expect(updated_files.map(&:name))
          .to match_array(%w(bun.lock))

        expect(updated_bun_lock.content)
          .to include("fetch-factory@0.2.0")
      end
    end
  end

  describe "without a package.json file" do
    let(:child_class) do
      Class.new(described_class) do
        def check_required_files
          %w(manifest).each do |filename|
            next if get_original_file(filename)

            raise Dependabot::DependencyFileNotFound.new(
              nil,
              "package.json not found."
            )
          end
        end
      end
    end
    let(:updater_instance) do
      child_class.new(
        dependency_files: files,
        dependencies: [dependency],
        credentials: [{
          "type" => "git_source",
          "host" => "github.com"
        }]
      )
    end

    let(:manifest) do
      Dependabot::DependencyFile.new(
        content: "a",
        name: "manifest",
        directory: "/path/to"
      )
    end
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "business",
        version: "1.5.0",
        package_manager: "bundler",
        requirements:
          [{ file: "manifest", requirement: "~> 1.4.0", groups: [], source: nil }]
      )
    end
    let(:files) { [manifest] }

    describe "new file updater" do
      subject { -> { updater_instance } }

      context "when the required file is present" do
        let(:files) { [manifest] }

        it "doesn't raise" do
          expect { updater_instance }.not_to raise_error
        end
      end

      context "when the required file is missing" do
        let(:files) { [] }

        it "raises" do
          expect { updater_instance }.to raise_error(Dependabot::DependencyFileNotFound)
        end
      end
    end

    describe "#get_original_file" do
      subject { updater_instance.send(:get_original_file, filename) }

      context "when the requested file is present" do
        let(:filename) { "manifest" }

        it { is_expected.to eq(manifest) }
      end

      context "when the requested file is not present" do
        let(:filename) { "package.json" }

        it { is_expected.to be_nil }
      end
    end
  end
end
