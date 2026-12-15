# typed: false
# Sorbet cannot resolve child-context error and URL fixtures. https://srb.help/7003
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/uv/file_updater/lock_file_updater"
require "dependabot/shared_helpers"

RSpec.describe Dependabot::Uv::FileUpdater::LockFileUpdater do
  let(:updater) do
    described_class.new(
      dependencies: dependencies,
      dependency_files: dependency_files,
      credentials: credentials,
      index_urls: index_urls,
      target_requirement: target_requirement
    )
  end

  let(:dependencies) { [dependency] }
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
  let(:index_urls) { [] }
  let(:target_requirement) { nil }

  let(:dependency) do
    Dependabot::Dependency.new(
      name: "requests",
      version: "2.23.0",
      requirements: [{
        file: "pyproject.toml",
        requirement: "==2.23.0",
        groups: [],
        source: nil
      }],
      previous_requirements: [{
        file: "pyproject.toml",
        requirement: ">=2.31.0",
        groups: [],
        source: nil
      }],
      previous_version: "2.32.3",
      package_manager: "uv"
    )
  end

  let(:pyproject_content) { fixture("pyproject_files", "uv_simple.toml") }
  let(:lockfile_content) { fixture("uv_locks", "simple.lock") }

  let(:pyproject_file) do
    Dependabot::DependencyFile.new(
      name: "pyproject.toml",
      content: pyproject_content
    )
  end

  let(:lockfile) do
    Dependabot::DependencyFile.new(
      name: "uv.lock",
      content: lockfile_content
    )
  end

  let(:dependency_files) { [pyproject_file, lockfile] }

  describe "#updated_dependency_files" do
    subject(:updated_files) { updater.updated_dependency_files }

    before do
      allow(updater).to receive_messages(
        updated_pyproject_content: updated_pyproject_content,
        updated_lockfile_content_for: updated_lockfile_content
      )
    end

    let(:updated_pyproject_content) do
      pyproject_content.sub(
        "requests>=2.31.0",
        "requests==2.23.0"
      )
    end

    let(:updated_lockfile_content) do
      lockfile_content.sub(
        /name = "requests"\nversion = "2\.32\.3"/, # rubocop:disable Style/RedundantRegexpArgument
        'name = "requests"\nversion = "2.23.0"'
      )
    end

    it "returns updated pyproject.toml and lockfile" do
      expect(updated_files.count).to eq(2)

      pyproject = updated_files.find { |f| f.name == "pyproject.toml" }
      expect(pyproject.content).to include("requests==2.23.0")

      lockfile = updated_files.find { |f| f.name == "uv.lock" }
      expect(lockfile.content).to include('name = "requests"')
      expect(lockfile.content).to include('version = "2.23.0"')
    end

    context "with platform specific environment markers" do
      let(:pyproject_content) do
        <<~TOML
          [project]
          name = "example"
          version = "1.0.0"
          dependencies = [
            "pyad>=0.6.0 ; sys_platform == 'win32'",
            "pywin32>=310; sys_platform == 'win32'",
            "colorama>=0.4.6"
          ]
        TOML
      end

      let(:lockfile_content) { "original lock content" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "pywin32",
          version: "311",
          requirements: [{
            file: "pyproject.toml",
            requirement: ">=311",
            groups: [],
            source: nil
          }],
          previous_requirements: [{
            file: "pyproject.toml",
            requirement: ">=310",
            groups: [],
            source: nil
          }],
          package_manager: "uv"
        )
      end

      let(:updated_lockfile_content) { "updated lock content" }

      before do
        allow(updater).to receive(:updated_pyproject_content).and_call_original
        allow(updater).to receive(:updated_lockfile_content_for).and_return("updated lock content")
      end

      it "preserves environment markers for all dependencies" do
        pyproject = updated_files.find { |f| f.name == "pyproject.toml" }

        expect(pyproject.content)
          .to include("pyad>=0.6.0 ; sys_platform == 'win32'")
        expect(pyproject.content)
          .to include("pywin32>=311; sys_platform == 'win32'")
      end
    end

    context "when the lockfile doesn't change" do
      before do
        allow(updater).to receive(:updated_lockfile_content).and_return(lockfile_content)
      end

      it "raises an error" do
        expect { updated_files }
          .to raise_error(Dependabot::DependencyFileContentNotChanged, "Expected lockfile to change!")
      end
    end

    context "when UV dependency resolution fails" do
      before do
        allow(updater).to receive(:updated_lockfile_content_for).and_call_original
        allow(updater).to receive(:run_command).and_raise(error)
      end

      context "with 'No solution found when resolving dependencies' error" do
        let(:error) do
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(
            message: uv_dependency_conflict_error,
            error_context: {}
          )
        end

        let(:uv_dependency_conflict_error) do
          <<~ERROR
            Using CPython 3.12.11 interpreter at: /usr/local/.pyenv/versions/3.12.11/bin/python3.12
            × No solution found when resolving dependencies:
            ╰─▶ Because awscli==1.42.35 depends on botocore==1.40.35 and boto3==1.40.51
                depends on botocore>=1.40.51,<1.41.0, we can conclude that
                awscli==1.42.35 and boto3==1.40.51 are incompatible.
                And because your project depends on awscli==1.42.35 and boto3==1.40.51,
                we can conclude that your project's requirements are unsatisfiable.
          ERROR
        end

        it "raises a DependencyFileNotResolvable error with the detailed UV error message" do
          expect { updated_files }.to raise_error(Dependabot::DependencyFileNotResolvable) do |error|
            expect(error.message).to include("No solution found when resolving dependencies")
            expect(error.message).to include("Because awscli==1.42.35 depends on botocore==1.40.35")
            expect(error.message).to include("we can conclude that your project's requirements are unsatisfiable")
          end
        end
      end

      context "with RESOLUTION_IMPOSSIBLE_ERROR error" do
        let(:error) do
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(
            message: "ResolutionImpossible: Could not find a version that satisfies the requirement",
            error_context: {}
          )
        end

        it "raises a DependencyFileNotResolvable error with the detailed UV error message" do
          expect { updated_files }.to raise_error(Dependabot::DependencyFileNotResolvable, /ResolutionImpossible/)
        end
      end

      context "with 'Failed to build' error" do
        let(:error) do
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(
            message: uv_build_failed_error,
            error_context: {}
          )
        end

        let(:uv_build_failed_error) do
          <<~ERROR
            Using CPython 3.12.11 interpreter at: /usr/local/.pyenv/versions/3.12.11/bin/python3.12
            × Failed to build `pygraph @
            │ file://dependabot_tmp_dir`
            ├─▶ The build backend returned an error
            ╰─▶ Call to `hatchling.build.prepare_metadata_for_build_editable` failed
                (exit status: 1)

                [stderr]
                Traceback (most recent call last):
                  File "<string>", line 14, in <module>
                LookupError: Error getting the version from source
                `vcs`: setuptools-scm was unable to detect version for
                dependabot_tmp_dir.

                Make sure you're either building from a fully intact git repository
                or PyPI tarballs. Most other sources (such as GitHub's tarballs, a git
                checkout without the .git folder) don't contain the necessary metadata
                and will not work.
          ERROR
        end

        it "raises a DependencyFileNotResolvable error with the detailed UV error message" do
          expect { updated_files }.to raise_error(Dependabot::DependencyFileNotResolvable) do |error|
            expect(error.message).to include("Failed to build")
            expect(error.message).to include("setuptools-scm was unable to detect version")
            expect(error.message).to include("Make sure you're either building from a fully intact git repository")
          end
        end
      end

      context "when error is unrecognized" do
        let(:error) do
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(
            message: "Some other error",
            error_context: {}
          )
        end

        it "raises the original error" do
          expect { updated_files }.to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, /Some other error/)
        end
      end
    end

    context "with pyproject preparation" do
      before do
        pyproject_preparer = instance_double(Dependabot::Uv::FileUpdater::PyprojectPreparer)

        allow(Dependabot::Uv::FileUpdater::PyprojectPreparer).to receive(:new)
          .and_return(pyproject_preparer)

        allow(pyproject_preparer).to receive_messages(
          update_python_requirement: "python requirement updated content",
          sanitize: "sanitized content"
        )

        # Mock the command execution
        allow(updater).to receive(:run_command).and_return(true)
        allow(File).to receive(:read).with("uv.lock").and_return(updated_lockfile_content)
      end

      it "prepares the pyproject file correctly" do
        expect(Dependabot::Uv::FileUpdater::PyprojectPreparer).to receive(:new)
        updated_files
      end
    end

    context "with TOML parsing" do
      let(:lockfile_content) { fixture("uv_locks", "minimal.lock") }
      let(:updated_lockfile_content) { fixture("uv_locks", "minimal_updated.lock") }

      # Simulate a change to the python version in the updated lockfile
      let(:modified_lockfile_content) do
        content = updated_lockfile_content.dup
        content.sub('requires-python = ">=3.9"', 'requires-python = ">=3.8"')
      end

      before do
        allow(updater).to receive(:updated_lockfile_content_for).and_return(modified_lockfile_content)
      end

      it "preserves the original requires-python value and updates the package section" do
        updated_lock = updated_files.find { |f| f.name == "uv.lock" }
        expect(updated_lock.content).to include('requires-python = ">=3.9"')
        expect(updated_lock.content).to include('name = "requests"')
        expect(updated_lock.content).to include('version = "2.32.3"')
        expect(updated_lock.content).to include("requests-2.32.3.tar.gz")
        expect(updated_lock.content).to include("requests-2.32.3-py3-none-any.whl")

        expect(updated_lock.content).not_to include('requires-python = ">=3.8"')
        expect(updated_lock.content).not_to include('version = "2.31.0"')
        expect(updated_lock.content).not_to include("requests-2.31.0.tar.gz")
        expect(updated_lock.content).not_to include("requests-2.31.0-py3-none-any.whl")
      end
    end

    context "when updating a build-system-only dependency" do
      let(:pyproject_content) { fixture("pyproject_files", "build_system_pinned.toml") }
      let(:lockfile_content) { fixture("uv_locks", "build_system_pinned.lock") }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "hatchling",
          version: "1.28.0",
          requirements: [{
            file: "pyproject.toml",
            requirement: "==1.28.0",
            groups: ["build-system"],
            source: nil
          }],
          previous_requirements: [{
            file: "pyproject.toml",
            requirement: "==1.27",
            groups: ["build-system"],
            source: nil
          }],
          previous_version: "1.27",
          package_manager: "uv"
        )
      end

      it "updates only pyproject.toml, not the lockfile" do
        allow(updater).to receive(:updated_pyproject_content).and_return(
          pyproject_content.sub('"hatchling==1.27"', '"hatchling==1.28.0"')
        )

        updated_dependency_files = updater.updated_dependency_files

        # Should update pyproject.toml
        pyproj = updated_dependency_files.find { |f| f.name == "pyproject.toml" }
        expect(pyproj).not_to be_nil
        expect(pyproj.content).to include('"hatchling==1.28.0"')

        # Should NOT include lockfile in updated files
        expect(updated_dependency_files.map(&:name)).not_to include("uv.lock")
      end

      context "when lockfile generation raises UpdateNotPossible" do
        let(:lockfile_content) do
          <<~TOML
            version = 1

            [[package]]
            name = "hatchling"
            version = "1.27"
            source = { registry = "https://pypi.org/simple" }
          TOML
        end

        it "returns the manifest update without the lockfile" do
          allow(updater).to receive(:updated_pyproject_content).and_return(
            pyproject_content.sub('"hatchling==1.27"', '"hatchling==1.28.0"')
          )
          allow(updater).to receive(:updated_lockfile_content_for)
            .and_raise(Dependabot::UpdateNotPossible.new(["hatchling"]))

          updated_dependency_files = updater.updated_dependency_files

          expect(updated_dependency_files.map(&:name)).to eq(["pyproject.toml"])
          expect(updated_dependency_files.first.content).to include('"hatchling==1.28.0"')
        end
      end
    end

    context "when a build-system dependency matches the local project name" do
      let(:pyproject_content) do
        <<~TOML
          [build-system]
          requires = ["local-collision-987xyz==0.2.0"]
          build-backend = "setuptools.build_meta"

          [project]
          name = "local-collision-987xyz"
          version = "0.1.0"
          dependencies = []
        TOML
      end

      let(:lockfile_content) do
        <<~TOML
          version = 1
          revision = 5
          requires-python = ">=3.11"

          [[package]]
          name = "local-collision-987xyz"
          version = "0.1.0"
          source = { editable = "." }
        TOML
      end

      let(:updated_pyproject_content) do
        pyproject_content.sub("local-collision-987xyz==0.2.0", "local-collision-987xyz==0.3.0")
      end

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "local-collision-987xyz",
          version: "0.3.0",
          requirements: [{
            file: "pyproject.toml",
            requirement: "==0.3.0",
            groups: ["build-system"],
            source: nil
          }],
          previous_requirements: [{
            file: "pyproject.toml",
            requirement: "==0.2.0",
            groups: ["build-system"],
            source: nil
          }],
          previous_version: "0.2.0",
          package_manager: "uv"
        )
      end

      it "updates only pyproject.toml without regenerating the lockfile" do
        expect(updater).not_to receive(:updated_lockfile_content_for)

        updated_dependency_files = updater.updated_dependency_files

        expect(updated_dependency_files.map(&:name)).to eq(["pyproject.toml"])
        expect(updated_dependency_files.first.content).to include("local-collision-987xyz==0.3.0")
      end
    end

    context "when updating a dependency declared only in build-system" do
      let(:pyproject_content) do
        <<~TOML
          [build-system]
          requires = ["semver~=3.0"]
          build-backend = "setuptools.build_meta"

          [project]
          name = "static-build-only-check"
          version = "0.1.0"
          requires-python = ">=3.11,<4"
          dependencies = []
        TOML
      end

      let(:lockfile_content) { fixture("uv_locks", "semver_build_system_only.lock") }
      let(:updated_pyproject_content) { pyproject_content }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "semver",
          version: "3.1.3",
          requirements: [{
            file: "pyproject.toml",
            requirement: "~=3.0",
            groups: ["build-system"],
            source: nil
          }],
          previous_requirements: [{
            file: "pyproject.toml",
            requirement: "~=3.0",
            groups: ["build-system"],
            source: nil
          }],
          previous_version: "3.1.1",
          package_manager: "uv"
        )
      end

      it "does not regenerate a lockfile that does not contain the dependency" do
        expect(updater).not_to receive(:updated_lockfile_content_for)
        expect(updated_files).to be_empty
      end

      context "when the dependency is also locked transitively" do
        let(:pyproject_content) do
          super().sub("static-build-only-check", "build-transitive-check") +
            <<~TOML

              [dependency-groups]
              test = ["version-query~=1.8"]
            TOML
        end
        let(:lockfile_content) { fixture("uv_locks", "semver_transitive_3.1.1.lock") }
        let(:updated_lockfile_content) { fixture("uv_locks", "semver_transitive_3.1.3.lock") }

        it "updates only the lockfile" do
          expect(updated_files.map(&:name)).to eq(["uv.lock"])
          expect(updated_files.first.content).to include('version = "3.1.3"')
        end

        context "when the lockfile already has the target version" do
          let(:lockfile_content) { fixture("uv_locks", "semver_transitive_3.1.3.lock") }
          let(:updated_lockfile_content) { lockfile_content }
          let(:dependency) do
            Dependabot::Dependency.new(
              name: "semver",
              version: "3.1.3",
              requirements: [{
                file: "pyproject.toml",
                requirement: "==3.1.3",
                groups: ["build-system"],
                source: nil
              }],
              previous_requirements: [{
                file: "pyproject.toml",
                requirement: "~=3.0",
                groups: ["build-system"],
                source: nil
              }],
              previous_version: "3.1.1",
              package_manager: "uv"
            )
          end
          let(:updated_pyproject_content) { pyproject_content.sub("semver~=3.0", "semver==3.1.3") }

          it "returns the manifest update without the unchanged lockfile" do
            expect(updated_files.map(&:name)).to eq(["pyproject.toml"])
            expect(updated_files.first.content).to include("semver==3.1.3")
          end
        end

        context "when lockfile resolution fails" do
          let(:dependency) do
            Dependabot::Dependency.new(
              name: "semver",
              version: "3.1.3",
              requirements: [{
                file: "pyproject.toml",
                requirement: "==3.1.3",
                groups: ["build-system"],
                source: nil
              }],
              previous_requirements: [{
                file: "pyproject.toml",
                requirement: "~=3.0",
                groups: ["build-system"],
                source: nil
              }],
              previous_version: "3.1.1",
              package_manager: "uv"
            )
          end
          let(:updated_pyproject_content) { pyproject_content.sub("semver~=3.0", "semver==3.1.3") }

          before do
            allow(updater).to receive(:updated_lockfile_content_for)
              .and_raise(Dependabot::DependencyFileNotResolvable, "No solution found")
          end

          it "returns the manifest update when uv cannot resolve the lockfile" do
            expect(updated_files.map(&:name)).to eq(["pyproject.toml"])
            expect(updated_files.first.content).to include("semver==3.1.3")
          end

          it "does not suppress unexpected lockfile errors" do
            allow(updater).to receive(:updated_lockfile_content_for).and_raise("unexpected error")

            expect { updated_files }.to raise_error("unexpected error")
          end
        end

        context "when the build-system requirement also changes" do
          let(:dependency) do
            Dependabot::Dependency.new(
              name: "semver",
              version: "3.1.3",
              requirements: [{
                file: "pyproject.toml",
                requirement: "~=3.1.3",
                groups: ["build-system"],
                source: nil
              }],
              previous_requirements: [{
                file: "pyproject.toml",
                requirement: "~=3.0",
                groups: ["build-system"],
                source: nil
              }],
              previous_version: "3.1.1",
              package_manager: "uv"
            )
          end
          let(:updated_pyproject_content) { pyproject_content.sub("semver~=3.0", "semver~=3.1.3") }

          it "updates both the manifest and lockfile" do
            expect(updated_files.map(&:name)).to eq(["pyproject.toml", "uv.lock"])
            expect(updated_files.last.content).to include('version = "3.1.3"')
          end
        end
      end
    end

    context "when a build-system dependency is also a runtime dependency" do
      let(:pyproject_content) do
        <<~TOML
          [build-system]
          requires = ["semver~=3.0"]
          build-backend = "setuptools.build_meta"

          [project]
          name = "static-runtime-check"
          version = "0.1.0"
          requires-python = ">=3.11,<4"
          dependencies = ["semver~=3.0"]
        TOML
      end

      let(:lockfile_content) { fixture("uv_locks", "semver_runtime_3.1.1.lock") }
      let(:updated_lockfile_content) { fixture("uv_locks", "semver_runtime_3.1.3.lock") }
      let(:updated_pyproject_content) { pyproject_content }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "semver",
          version: "3.1.3",
          requirements: [
            {
              file: "pyproject.toml",
              requirement: "~=3.0",
              groups: ["build-system"],
              source: nil
            },
            {
              file: "pyproject.toml",
              requirement: "~=3.0",
              groups: [],
              source: nil
            }
          ],
          previous_requirements: [
            {
              file: "pyproject.toml",
              requirement: "~=3.0",
              groups: ["build-system"],
              source: nil
            },
            {
              file: "pyproject.toml",
              requirement: "~=3.0",
              groups: [],
              source: nil
            }
          ],
          previous_version: "3.1.1",
          package_manager: "uv"
        )
      end

      it "updates only the lockfile" do
        updated_dependency_files = updater.updated_dependency_files

        expect(updated_dependency_files.map(&:name)).to eq(["uv.lock"])

        lockfile = updated_dependency_files.find { |file| file.name == "uv.lock" }
        expect(lockfile.content).to include('version = "3.1.3"')
      end
    end

    context "when updating a regular dependency" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_simple.toml") }
      let(:lockfile_content) { fixture("uv_locks", "simple.lock") }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "requests",
          version: "2.33.0",
          requirements: [{
            file: "pyproject.toml",
            requirement: ">=2.33.0",
            groups: [],
            source: nil
          }],
          previous_requirements: [{
            file: "pyproject.toml",
            requirement: ">=2.31.0",
            groups: [],
            source: nil
          }],
          previous_version: "2.32.3",
          package_manager: "uv"
        )
      end

      it "updates both pyproject.toml and lockfile" do
        updated_lockfile = lockfile_content.sub('version = "2.32.3"', 'version = "2.33.0"')
        updated_pyproject = pyproject_content.sub("requests>=2.31.0", "requests>=2.33.0")

        allow(updater).to receive_messages(
          updated_pyproject_content: updated_pyproject,
          updated_lockfile_content_for: updated_lockfile
        )

        updated_dependency_files = updater.updated_dependency_files

        # Should update both files
        expect(updated_dependency_files.map(&:name)).to include("pyproject.toml")
        expect(updated_dependency_files.map(&:name)).to include("uv.lock")

        pyproj = updated_dependency_files.find { |f| f.name == "pyproject.toml" }
        expect(pyproj.content).to include("requests>=2.33.0")

        lockfile = updated_dependency_files.find { |f| f.name == "uv.lock" }
        expect(lockfile.content).to include('version = "2.33.0"')
      end
    end

    context "when updating a workspace member dependency" do
      let(:pyproject_content) do
        <<~TOML
          [project]
          name = "workspace-root"
          version = "0.1.0"
          dependencies = ["my-package"]

          [tool.uv.workspace]
          members = ["packages/my-package"]

          [tool.uv.sources]
          my-package = { workspace = true }
        TOML
      end

      let(:workspace_member_pyproject) do
        Dependabot::DependencyFile.new(
          name: "packages/my-package/pyproject.toml",
          support_file: true,
          content: <<~TOML
            [project]
            name = "my-package"
            version = "0.1.0"
            dependencies = [
              "click>=8.1.0",
            ]
          TOML
        )
      end

      let(:dependency_files) { [pyproject_file, lockfile, workspace_member_pyproject] }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "click",
          version: "8.2.0",
          requirements: [{
            file: "packages/my-package/pyproject.toml",
            requirement: ">=8.2.0",
            groups: [],
            source: nil
          }],
          previous_requirements: [{
            file: "packages/my-package/pyproject.toml",
            requirement: ">=8.1.0",
            groups: [],
            source: nil
          }],
          previous_version: "8.1.0",
          package_manager: "uv"
        )
      end

      it "returns the updated workspace member manifest and lockfile" do
        updated_lockfile = lockfile_content.sub('version = "2.32.3"', 'version = "8.2.0"')

        allow(updater).to receive(:updated_lockfile_content_for).and_return(updated_lockfile)

        updated_dependency_files = updater.updated_dependency_files

        expect(updated_dependency_files.map(&:name)).to include("packages/my-package/pyproject.toml")
        expect(updated_dependency_files.map(&:name)).to include("uv.lock")
        expect(updated_dependency_files.map(&:name)).not_to include("pyproject.toml")

        member_pyproject = updated_dependency_files.find { |f| f.name == "packages/my-package/pyproject.toml" }
        expect(member_pyproject.content).to include('"click>=8.2.0"')
        expect(member_pyproject.support_file).to be(false)

        updated_lock = updated_dependency_files.find { |f| f.name == "uv.lock" }
        expect(updated_lock.content).to include('version = "8.2.0"')
      end
    end
  end

  describe "#updated_pyproject_content_for" do
    subject(:updated_content) { updater.send(:updated_pyproject_content_for, pyproject_file) }

    context "when only the git tag of a [tool.uv.sources] pin moved" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_git_tag_sources.toml") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "tagged-package",
          version: nil,
          requirements: [{
            file: "pyproject.toml",
            requirement: nil,
            groups: [],
            source: { type: "git", url: "https://github.com/example/tagged.git", ref: "1.3.0" }
          }],
          previous_requirements: [{
            file: "pyproject.toml",
            requirement: nil,
            groups: [],
            source: { type: "git", url: "https://github.com/example/tagged.git", ref: "1.2.3" }
          }],
          package_manager: "uv"
        )
      end

      context "when the file spells the key differently from the dependency name" do
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "other-tagged-package",
            version: nil,
            requirements: [{
              file: "pyproject.toml", requirement: nil, groups: [],
              source: { type: "git", url: "https://github.com/example/other.git", ref: "8.0.0" }
            }],
            previous_requirements: [{
              file: "pyproject.toml", requirement: nil, groups: [],
              source: { type: "git", url: "https://github.com/example/other.git", ref: "7.8.9" }
            }],
            package_manager: "uv"
          )
        end

        # The table key is Other_Tagged_Package; uv resolves it under PEP 508 normalisation, so the
        # updater has to find the file's own spelling back from the normalised dependency name
        it "finds the key back and moves its tag" do
          expect(updated_content).to include("Other_Tagged_Package = { git = ")
          expect(updated_content).to include('other.git", tag = "8.0.0" }')
        end
      end

      it "moves that entry's tag and no other" do
        # acme-tagged-package precedes it in the file, ends with its name and carries the same tag,
        # so an unanchored substitution would move this line instead
        expect(updated_content).to include('acme-tagged.git", tag = "1.2.3"')
        expect(updated_content).to include('tagged.git", tag = "1.3.0"')
        expect(updated_content).to include('other.git", tag = "7.8.9"')
        expect(updated_content).to include('branch = "main"')
        expect(updated_content).to include('untagged-package = { git = "https://github.com/example/untagged.git" }')
      end

      # The table boundary is written to, so an off-by-one on the span eats the next table's bracket
      # and the updater emits invalid TOML
      it "leaves the table that follows byte for byte" do
        expect(updated_content).to include("\n[tool.other]\n")
        expect(updated_content).to include('decoy.git", tag = "1.2.3"')
      end
    end
  end

  describe "#moved_tag?" do
    let(:table) do
      <<~TOML
        [tool.uv.sources]
        pkg = { git = "https://example.com/pkg.git", tag = "1.4.0" }
      TOML
    end

    it { expect(updater.send(:moved_tag?, table, "pkg", "1.4.0")).to be(true) }
    it { expect(updater.send(:moved_tag?, table, "pkg", "9.9.9")).to be(false) }
    it { expect(updater.send(:moved_tag?, table, "absent", "1.4.0")).to be(false) }
    it { expect(updater.send(:moved_tag?, "[tool.uv.sources\npkg = {", "pkg", "1.4.0")).to be(false) }
  end

  describe "#updated_pyproject_content_for with a quoted copy of the sources table" do
    subject(:updated) { updater.send(:updated_pyproject_content_for, pyproject_file) }

    # The table is found by pattern over raw text, so a copy quoted inside a string can answer for
    # the real one. Editing prose and reporting a bump is the outcome to prevent.
    let(:pyproject_content) do
      <<~TOML
        [project]
        name = "example"
        version = "0.1.0"
        requires-python = ">=3.9"
        dependencies = ["pkg"]
        readme = { content-type = "text/markdown", text = """
        [tool.uv.sources]
        pkg = { git = "https://example.com/pkg.git", tag = "1.2.3" }
        """ }

        [tool.uv.sources]
        pkg = { git = "https://example.com/pkg.git", tag = "1.2.3" }
      TOML
    end
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "pkg",
        version: "0.1.0",
        requirements: [{
          file: "pyproject.toml", requirement: nil, groups: [],
          source: { type: "git", url: "https://example.com/pkg.git", ref: "1.4.0" }
        }],
        previous_requirements: [{
          file: "pyproject.toml", requirement: nil, groups: [],
          source: { type: "git", url: "https://example.com/pkg.git", ref: "1.2.3" }
        }],
        package_manager: "uv"
      )
    end

    it "reports no change rather than editing the prose" do
      expect { updated }.to raise_error(Dependabot::DependencyFileContentNotChanged)
    end
  end

  describe "#updated_pyproject_content_for on a manifest that does not declare the source" do
    subject(:updated) { updater.send(:updated_pyproject_content_for, member_file) }

    # updated_git_requirements stamps the resolved source onto every requirement of the merged
    # dependency, including one from a workspace member that declares only the package. That file has
    # nothing to rewrite, and had nothing to rewrite before this either.
    let(:member_file) do
      Dependabot::DependencyFile.new(
        name: "packages/member/pyproject.toml",
        content: "[project]\nname = \"m\"\nversion = \"0.1.0\"\ndependencies = [\"pkg\"]\n"
      )
    end
    let(:dependency_files) { [pyproject_file, member_file, lockfile] }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "pkg",
        version: "0.1.0",
        requirements: [{
          file: "packages/member/pyproject.toml", requirement: nil, groups: [],
          source: { type: "git", url: "https://example.com/pkg.git", ref: "1.4.0" }
        }],
        previous_requirements: [{
          file: "packages/member/pyproject.toml", requirement: nil, groups: [], source: nil
        }],
        package_manager: "uv"
      )
    end

    it "hands the file back unchanged instead of failing the job" do
      expect(updated).to eq(member_file.content)
    end
  end

  describe "#raw_source_key" do
    let(:content) { fixture("pyproject_files", "uv_git_tag_sources.toml") }

    # uv resolves a source under PEP 508 normalisation, so the dependency name reaching the updater is
    # normalised while the file keeps the author's spelling; the updater has to find that back
    it "returns the key as the file spells it" do
      expect(updater.send(:raw_source_key, content, "other-tagged-package", "7.8.9")).to eq("Other_Tagged_Package")
    end

    it "returns nil when no key matches" do
      expect(updater.send(:raw_source_key, content, "absent-package", "1.0.0")).to be_nil
    end

    it "returns nil when the manifest has no sources table" do
      expect(updater.send(:raw_source_key, "[project]\nname = \"p\"\n", "pkg", "1.0.0")).to be_nil
    end

    # Two keys normalising the same is what made a shared regex insufficient: only the ref says which
    # entry the parser attached, and picking the other one fails the job
    it "picks the key whose entry carries the ref, not merely the first that normalises" do
      colliding = <<~TOML
        [tool.uv.sources]
        pkg = { git = "https://example.com/a.git", branch = "main" }
        Pkg = { git = "https://example.com/b.git", tag = "1.2.3" }
      TOML

      expect(updater.send(:raw_source_key, colliding, "pkg", "1.2.3")).to eq("Pkg")
    end

    # TomlRB is stricter than the tomli the Python helper uses, and the text handed here has been
    # rewritten by regex, so a refusal must leave the pin alone rather than fail the job
    it "returns nil when the manifest is not valid TOML" do
      expect(updater.send(:raw_source_key, "[tool.uv.sources\npkg = {", "pkg", "1.0.0")).to be_nil
    end
  end

  describe "#git_tag_moved?" do
    let(:git) { { type: "git", url: "https://github.com/example/tagged.git", ref: "1.2.3" } }

    def req(source)
      Dependabot::DependencyRequirement.create(
        file: "pyproject.toml", requirement: "*", groups: [], source: source
      )
    end

    it { expect(updater.send(:git_tag_moved?, req(git.merge(ref: "1.3.0")), req(git))).to be(true) }
    it { expect(updater.send(:git_tag_moved?, req(git), req(git))).to be(false) }
    it { expect(updater.send(:git_tag_moved?, req(git.merge(ref: nil)), req(git))).to be(false) }
    it { expect(updater.send(:git_tag_moved?, req(git.merge(type: "registry")), req(git))).to be(false) }
    it { expect(updater.send(:git_tag_moved?, req(git.merge(ref: "1.3.0")), req(nil))).to be(false) }
    it { expect(updater.send(:git_tag_moved?, req(git), req(git.merge(ref: nil)))).to be(false) }

    # The only shape the nil-ref guard below does not already cover: a previous source that is not
    # git and still carries a ref. Taking the git path there loses the ordinary requirement rewrite.
    it "is false when the previous source carries a ref under another type" do
      expect(updater.send(:git_tag_moved?, req(git.merge(ref: "1.3.0")), req(git.merge(type: "registry"))))
        .to be(false)
    end
  end

  describe "with a requirements.txt or requirements.in file only" do
    let(:dependencies) do
      [
        Dependabot::Dependency.new(
          name: "requests",
          version: "2.23.0",
          requirements: [{
            file: "requirements.txt",
            requirement: "==2.23.0",
            groups: [],
            source: nil
          }],
          previous_requirements: [{
            file: "requirements.txt",
            requirement: ">=2.31.0",
            groups: [],
            source: nil
          }],
          previous_version: "2.32.3",
          package_manager: "uv"
        )
      ]
    end
    let(:dependency_files) do
      [
        Dependabot::DependencyFile.new(
          name: "requirements.txt",
          content: fixture("requirements/uv_pip_compile_requests.txt")
        ),
        Dependabot::DependencyFile.new(
          name: "requirements.in",
          content: fixture("pip_compile_files/requests.in")
        )
      ]
    end

    it "ignores the requirements file" do
      expect(updater.updated_dependency_files).to be_empty
    end
  end

  describe "with repo_contents_path" do
    let(:repo_contents_path) { "/tmp/test_repo" }
    let(:updater) do
      described_class.new(
        dependencies: dependencies,
        dependency_files: dependency_files,
        credentials: credentials,
        index_urls: index_urls,
        repo_contents_path: repo_contents_path
      )
    end

    it "stores the repo_contents_path" do
      expect(updater.repo_contents_path).to eq(repo_contents_path)
    end

    it "uses in_a_temporary_repo_directory with repo_contents_path" do
      allow(updater).to receive(:updated_pyproject_content).and_return("updated content")
      allow(Dependabot::SharedHelpers).to receive(:in_a_temporary_repo_directory)
        .and_yield
      allow(Dependabot::SharedHelpers).to receive(:with_git_configured).and_yield
      allow(updater).to receive(:write_temporary_dependency_files)
      allow(updater).to receive(:setup_python_environment)
      allow(updater).to receive(:run_update_command)
      allow(File).to receive(:read).with("uv.lock").and_return("updated lockfile")

      updater.send(:updated_lockfile_content_for, "test content")

      expect(Dependabot::SharedHelpers).to have_received(:in_a_temporary_repo_directory)
        .with("/", repo_contents_path)
    end

    context "when repo_contents_path is nil" do
      let(:repo_contents_path) { nil }

      it "passes nil to in_a_temporary_repo_directory" do
        allow(updater).to receive(:updated_pyproject_content).and_return("updated content")
        allow(Dependabot::SharedHelpers).to receive(:in_a_temporary_repo_directory)
          .and_yield
        allow(Dependabot::SharedHelpers).to receive(:with_git_configured).and_yield
        allow(updater).to receive(:write_temporary_dependency_files)
        allow(updater).to receive(:setup_python_environment)
        allow(updater).to receive(:run_update_command)
        allow(File).to receive(:read).with("uv.lock").and_return("updated lockfile")

        updater.send(:updated_lockfile_content_for, "test content")

        expect(Dependabot::SharedHelpers).to have_received(:in_a_temporary_repo_directory)
          .with("/", nil)
      end
    end
  end

  describe "#lock_index_options" do
    subject(:lock_index_options) { updater.send(:lock_index_options) }

    let(:credentials) do
      [
        Dependabot::Credential.new(
          {
            "type" => "python_index",
            "index-url" => "https://example.com/simple",
            "token" => "token",
            "replaces-base" => false
          }
        ),
        Dependabot::Credential.new(
          {
            "type" => "python_index",
            "index-url" => "https://another.com/simple",
            "token" => "another_token",
            "replaces-base" => true
          }
        )
      ]
    end

    it "matches authed urls to correct option index flags" do
      expect(lock_index_options).to include("--default-index https://another_token@another.com/simple")
      expect(lock_index_options).to include("--index https://token@example.com/simple")
    end

    context "when multiple credentials have replaces-base true" do
      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://first.example.com/simple",
              "token" => "first_token",
              "replaces-base" => true
            }
          ),
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://second.example.com/simple",
              "token" => "second_token",
              "replaces-base" => true
            }
          )
        ]
      end

      it "only emits --default-index once and uses --index for additional replaces-base credentials" do
        default_index_options = lock_index_options.select { |opt| opt.start_with?("--default-index") }
        index_options = lock_index_options.select { |opt| opt.start_with?("--index") }

        expect(default_index_options.length).to eq(1)
        expect(default_index_options.first).to include("first_token@first.example.com/simple")
        expect(index_options.length).to eq(1)
        expect(index_options.first).to include("second_token@second.example.com/simple")
      end
    end

    context "with an explicit index in pyproject.toml" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_explicit_index.toml") }

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://private-pypi.example.com/simple",
              "token" => "secret_token",
              "replaces-base" => false
            }
          )
        ]
      end

      it "does not include --index flag for explicit indices" do
        options = lock_index_options.join(" ")
        expect(options).not_to include("--index")
        expect(options).not_to include("--default-index")
      end
    end

    context "with mixed explicit and non-explicit indices in pyproject.toml" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_mixed_explicit_indices.toml") }

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://private-pypi.example.com/simple",
              "token" => "explicit_token",
              "replaces-base" => false
            }
          ),
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://fallback-pypi.example.com/simple",
              "token" => "fallback_token",
              "replaces-base" => false
            }
          )
        ]
      end

      it "omits --index flags for all indices defined in pyproject.toml" do
        options = lock_index_options.join(" ")
        expect(options).not_to include("--index")
        expect(options).not_to include("--default-index")
      end
    end

    context "with a non-explicit index in pyproject.toml" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_non_explicit_index.toml") }

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://private-pypi.example.com/simple",
              "token" => "token",
              "replaces-base" => false
            }
          )
        ]
      end

      it "omits --index flag when the credential matches a non-explicit pyproject.toml index" do
        options = lock_index_options.join(" ")
        expect(options).not_to include("--index")
        expect(options).not_to include("--default-index")
      end
    end

    context "with replaces-base credential matching a pyproject.toml index" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_explicit_index.toml") }

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://private-pypi.example.com/simple",
              "token" => "secret_token",
              "replaces-base" => true
            }
          )
        ]
      end

      it "does not include CLI flags when credential matches a pyproject.toml index" do
        options = lock_index_options.join(" ")
        expect(options).not_to include("--default-index")
        expect(options).not_to include("--index")
      end
    end

    context "with replaces-base credential with trailing slash matching pyproject.toml index" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_explicit_index.toml") }

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://private-pypi.example.com/simple/",
              "token" => "secret_token",
              "replaces-base" => true
            }
          )
        ]
      end

      it "matches URLs ignoring trailing slashes for replaces-base credentials" do
        options = lock_index_options.join(" ")
        expect(options).not_to include("--default-index")
        expect(options).not_to include("--index")
      end
    end

    context "with credential URL not matching any pyproject.toml index" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_explicit_index.toml") }

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://unrelated-pypi.example.com/simple",
              "token" => "unrelated_token",
              "replaces-base" => false
            }
          )
        ]
      end

      it "includes --index flag for credentials not matching any configured index" do
        expect(lock_index_options).to include("--index https://unrelated_token@unrelated-pypi.example.com/simple")
      end
    end

    context "with URL matching that includes trailing slash differences" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_explicit_index.toml") }

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://private-pypi.example.com/simple/",
              "token" => "secret_token",
              "replaces-base" => false
            }
          )
        ]
      end

      it "matches URLs ignoring trailing slashes" do
        options = lock_index_options.join(" ")
        expect(options).not_to include("--index")
      end
    end

    context "when uv.lock registry URLs differ from credential index-url paths" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_simple.toml") }
      let(:lockfile_content) do
        <<~LOCK
          version = 1
          revision = 1

          [[package]]
          name = "requests"
          version = "2.32.3"
          source = { registry = "https://pypi.example.com/pypi" }
        LOCK
      end

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://pypi.example.com/",
              "token" => "token",
              "replaces-base" => false
            }
          )
        ]
      end

      it "uses uv.lock registry URLs for --index and applies credential auth" do
        expect(lock_index_options).to eq(["--index https://token@pypi.example.com/pypi"])
      end
    end

    context "when uv.lock has no matching registry for a credential" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_simple.toml") }
      let(:lockfile_content) do
        <<~LOCK
          version = 1
          revision = 1

          [[package]]
          name = "requests"
          version = "2.32.3"
          source = { registry = "https://pypi.org/simple" }
        LOCK
      end

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://private-pypi.example.com/simple",
              "token" => "token",
              "replaces-base" => false
            }
          )
        ]
      end

      it "falls back to the credential URL" do
        expect(lock_index_options).to eq(["--index https://token@private-pypi.example.com/simple"])
      end
    end

    context "when credentials share host but paths do not match the registry" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_simple.toml") }
      let(:lockfile_content) do
        <<~LOCK
          version = 1
          revision = 1

          [[package]]
          name = "requests"
          version = "2.32.3"
          source = { registry = "https://pypi.example.com/pypi" }
        LOCK
      end

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://pypi.example.com/repo-a",
              "token" => "token_a",
              "replaces-base" => false
            }
          ),
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://pypi.example.com/repo-b",
              "token" => "token_b",
              "replaces-base" => false
            }
          )
        ]
      end

      it "does not apply an unrelated credential token to the lockfile registry URL" do
        options = lock_index_options.join(" ")

        expect(options).not_to include("@pypi.example.com/pypi")
        expect(options).to include("--index https://token_a@pypi.example.com/repo-a")
        expect(options).to include("--index https://token_b@pypi.example.com/repo-b")
      end
    end

    context "when a root-scoped credential and a non-matching scoped credential share a host" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_simple.toml") }
      let(:lockfile_content) do
        <<~LOCK
          version = 1
          revision = 1

          [[package]]
          name = "requests"
          version = "2.32.3"
          source = { registry = "https://pypi.example.com/pypi" }
        LOCK
      end

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://pypi.example.com/repo-a",
              "token" => "token_a",
              "replaces-base" => false
            }
          ),
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://pypi.example.com/",
              "token" => "root_token",
              "replaces-base" => false
            }
          )
        ]
      end

      it "prefers the root-scoped credential for registry paths not under other scopes" do
        expect(lock_index_options).to include("--index https://root_token@pypi.example.com/pypi")
      end
    end

    context "with a pyproject.toml index URL containing embedded userinfo" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_index_with_userinfo.toml") }

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://private-pypi.example.com/simple",
              "token" => "secret_token",
              "replaces-base" => false
            }
          )
        ]
      end

      it "matches URLs ignoring userinfo in the pyproject.toml URL" do
        options = lock_index_options.join(" ")
        expect(options).not_to include("--index")
        expect(options).not_to include("--default-index")
      end
    end
  end

  describe "#pyproject_index_env_vars" do
    subject(:pyproject_index_env_vars) { updater.send(:pyproject_index_env_vars) }

    context "with an explicit index requiring authentication" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_explicit_index.toml") }

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://private-pypi.example.com/simple",
              "username" => "my_user",
              "password" => "my_password",
              "replaces-base" => false
            }
          )
        ]
      end

      it "returns environment variables for explicit index authentication" do
        expect(pyproject_index_env_vars).to include(
          "UV_INDEX_COMPANY_PYPI_USERNAME" => "my_user",
          "UV_INDEX_COMPANY_PYPI_PASSWORD" => "my_password"
        )
      end
    end

    context "with an explicit index using token authentication" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_explicit_index.toml") }

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://private-pypi.example.com/simple",
              "token" => "secret_token",
              "replaces-base" => false
            }
          )
        ]
      end

      it "returns environment variables with token as password" do
        expect(pyproject_index_env_vars).to include(
          "UV_INDEX_COMPANY_PYPI_PASSWORD" => "secret_token"
        )
      end
    end

    context "with no explicit indices but matching pyproject.toml index" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_non_explicit_index.toml") }

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://private-pypi.example.com/simple",
              "token" => "token",
              "replaces-base" => false
            }
          )
        ]
      end

      it "returns environment variables for matching pyproject.toml index" do
        expect(pyproject_index_env_vars).to include(
          "UV_INDEX_COMPANY_PYPI_PASSWORD" => "token"
        )
      end
    end

    context "with no matching pyproject.toml index" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_non_explicit_index.toml") }

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://unrelated-pypi.example.com/simple",
              "token" => "token",
              "replaces-base" => false
            }
          )
        ]
      end

      it "returns empty hash" do
        expect(pyproject_index_env_vars).to eq({})
      end
    end

    context "with mixed explicit and non-explicit indices" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_mixed_explicit_indices.toml") }

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://private-pypi.example.com/simple",
              "token" => "explicit_token",
              "replaces-base" => false
            }
          ),
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://fallback-pypi.example.com/simple",
              "token" => "fallback_token",
              "replaces-base" => false
            }
          )
        ]
      end

      it "returns environment variables for all indices defined in pyproject.toml" do
        expect(pyproject_index_env_vars).to include(
          "UV_INDEX_COMPANY_PYPI_PASSWORD" => "explicit_token"
        )
        expect(pyproject_index_env_vars).to include(
          "UV_INDEX_FALLBACK_PYPI_PASSWORD" => "fallback_token"
        )
      end
    end

    context "with replaces-base credential matching a pyproject.toml index" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_explicit_index.toml") }

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://private-pypi.example.com/simple",
              "username" => "my_user",
              "password" => "my_password",
              "replaces-base" => true
            }
          )
        ]
      end

      it "returns environment variables for replaces-base credentials matching pyproject.toml indices" do
        expect(pyproject_index_env_vars).to include(
          "UV_INDEX_COMPANY_PYPI_USERNAME" => "my_user",
          "UV_INDEX_COMPANY_PYPI_PASSWORD" => "my_password"
        )
      end
    end

    context "with replaces-base credential with trailing slash matching pyproject.toml index" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_explicit_index.toml") }

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://private-pypi.example.com/simple/",
              "username" => "my_user",
              "password" => "my_password",
              "replaces-base" => true
            }
          )
        ]
      end

      it "matches URLs ignoring trailing slashes for env var generation" do
        expect(pyproject_index_env_vars).to include(
          "UV_INDEX_COMPANY_PYPI_USERNAME" => "my_user",
          "UV_INDEX_COMPANY_PYPI_PASSWORD" => "my_password"
        )
      end
    end

    context "with a pyproject.toml index URL containing embedded userinfo" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_index_with_userinfo.toml") }

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://private-pypi.example.com/simple",
              "username" => "oauth2accesstoken",
              "password" => "my_token",
              "replaces-base" => false
            }
          )
        ]
      end

      it "matches URLs ignoring userinfo and returns environment variables" do
        expect(pyproject_index_env_vars).to include(
          "UV_INDEX_COMPANY_PYPI_USERNAME" => "oauth2accesstoken",
          "UV_INDEX_COMPANY_PYPI_PASSWORD" => "my_token"
        )
      end
    end
  end

  describe "#uv_indices" do
    subject(:uv_indices) { updater.send(:uv_indices) }

    context "with explicit index in pyproject.toml" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_explicit_index.toml") }

      it "parses index configuration correctly" do
        expect(uv_indices).to include(
          "company_pypi" => { "url" => "https://private-pypi.example.com/simple" }
        )
      end
    end

    context "with mixed indices in pyproject.toml" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_mixed_explicit_indices.toml") }

      it "parses all named indices regardless of explicit flag" do
        expect(uv_indices).to include(
          "company_pypi" => { "url" => "https://private-pypi.example.com/simple" },
          "fallback_pypi" => { "url" => "https://fallback-pypi.example.com/simple" }
        )
      end
    end

    context "with non-explicit index in pyproject.toml" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_non_explicit_index.toml") }

      it "parses the index URL" do
        expect(uv_indices).to include(
          "company_pypi" => { "url" => "https://private-pypi.example.com/simple" }
        )
      end
    end

    context "with no uv indices in pyproject.toml" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_simple.toml") }

      it "returns empty hash" do
        expect(uv_indices).to eq({})
      end
    end
  end

  describe "#normalize_index_url" do
    subject(:normalized) { updater.send(:normalize_index_url, url) }

    context "with a trailing slash" do
      let(:url) { "https://private-pypi.example.com/simple/" }

      it "strips the trailing slash" do
        expect(normalized).to eq("https://private-pypi.example.com/simple")
      end
    end

    context "with embedded userinfo" do
      let(:url) { "https://oauth2accesstoken@private-pypi.example.com/simple/" }

      it "strips both the userinfo and trailing slash" do
        expect(normalized).to eq("https://private-pypi.example.com/simple")
      end
    end

    context "with embedded username and password" do
      let(:url) { "https://user:secret@private-pypi.example.com/simple" }

      it "strips the full userinfo" do
        expect(normalized).to eq("https://private-pypi.example.com/simple")
      end
    end

    context "when the URL cannot be parsed by URI.parse" do
      # A userinfo password containing an unencoded slash raises URI::InvalidURIError;
      # the method must fall back to trailing-slash normalization without raising.
      let(:url) { "https://user:pa/ss@private-pypi.example.com/simple/" }

      it "falls back to chomping the trailing slash" do
        expect(normalized).to eq("https://user:pa/ss@private-pypi.example.com/simple")
      end
    end
  end

  describe "#lock_options_fingerprint" do
    subject(:lock_options_fingerprint) { updater.send(:lock_options_fingerprint, options) }

    let(:options) do
      "--default-index https://another.com/simple --index https://example.com/simple"
    end

    it "replaces sensitive information in the fingerprint with placeholders" do
      expect(lock_options_fingerprint).to eq("--default-index <default_index> --index <index>")
    end

    context "when multiple index options are present" do
      let(:options) do
        "--index https://token1@example.com/simple --index https://token2@example.com/simple " \
          "--default-index https://token3@default.example.com/simple"
      end

      it "redacts all index URLs" do
        expect(lock_options_fingerprint)
          .to eq("--index <index> --index <index> --default-index <default_index>")
      end
    end
  end

  describe "#run_update_command" do
    subject(:run_update_command) { updater.send(:run_update_command) }

    let(:credentials) do
      [
        Dependabot::Credential.new(
          {
            "type" => "python_index",
            "index-url" => "https://example.com/simple",
            "token" => "token",
            "replaces-base" => false
          }
        ),
        Dependabot::Credential.new(
          {
            "type" => "python_index",
            "index-url" => "https://another.com/simple",
            "token" => "another_token",
            "replaces-base" => true
          }
        )
      ]
    end

    before do
      allow(updater).to receive(:run_command)
    end

    it "includes the expected options in the command and fingerprint" do
      expected_command = "pyenv exec uv lock --upgrade-package requests==2.23.0 " \
                         "--index https://token@example.com/simple " \
                         "--default-index https://another_token@another.com/simple"
      expected_fingerprint = "pyenv exec uv lock --upgrade-package <dependency_name> " \
                             "--index <index> " \
                             "--default-index <default_index>"

      run_update_command

      expect(updater).to have_received(:run_command).with(
        expected_command,
        fingerprint: expected_fingerprint,
        env: {}
      )
    end

    context "when the dependency is pinned to a git tag" do
      let(:credentials) { [] }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "tagged-package",
          version: "1.3.0",
          requirements: [{
            file: "pyproject.toml",
            requirement: nil,
            groups: [],
            source: { type: "git", url: "https://github.com/example/tagged.git", ref: "1.3.0" }
          }],
          previous_requirements: [{
            file: "pyproject.toml",
            requirement: nil,
            groups: [],
            source: { type: "git", url: "https://github.com/example/tagged.git", ref: "1.2.3" }
          }],
          previous_version: "1.2.3",
          package_manager: "uv"
        )
      end

      context "when the source is a registry rather than git" do
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "tagged-package",
            version: "1.3.0",
            requirements: [{
              file: "pyproject.toml", requirement: nil, groups: [],
              source: { type: "registry", url: "https://example.com/simple" }
            }],
            package_manager: "uv"
          )
        end

        it "keeps the version specifier" do
          run_update_command

          expect(updater).to have_received(:run_command).with(
            "pyenv exec uv lock --upgrade-package tagged-package==1.3.0 ",
            fingerprint: "pyenv exec uv lock --upgrade-package <dependency_name> ",
            env: {}
          )
        end
      end

      # A workspace where one member pins the git source and another only states a constraint merges
      # into a single dependency. There is still no index the pin can be resolved against.
      context "when only one of the manifests pins the git source" do
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "tagged-package",
            version: "1.3.0",
            requirements: [{
              file: "pyproject.toml", requirement: nil, groups: [],
              source: { type: "git", url: "https://github.com/example/tagged.git", ref: "1.3.0" }
            }, {
              file: "member/pyproject.toml", requirement: ">=1.0.0", groups: [], source: nil
            }],
            package_manager: "uv"
          )
        end

        it "still asks uv to re-resolve the package by name" do
          run_update_command

          expect(updater).to have_received(:run_command).with(
            "pyenv exec uv lock --upgrade-package tagged-package ",
            fingerprint: "pyenv exec uv lock --upgrade-package <dependency_name> ",
            env: {}
          )
        end
      end

      it "asks uv to re-resolve the package by name, with no version specifier" do
        run_update_command

        expect(updater).to have_received(:run_command).with(
          "pyenv exec uv lock --upgrade-package tagged-package ",
          fingerprint: "pyenv exec uv lock --upgrade-package <dependency_name> ",
          env: {}
        )
      end
    end

    context "when dependency has extras" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "yt-dlp[default,curl-cffi]",
          version: "2025.6.9",
          requirements: [{
            file: "pyproject.toml",
            requirement: ">=2025.6.9",
            groups: [],
            source: nil
          }],
          previous_requirements: [{
            file: "pyproject.toml",
            requirement: ">=2024.7.25",
            groups: [],
            source: nil
          }],
          previous_version: "2024.7.25",
          package_manager: "uv"
        )
      end

      it "strips extras from the package name in the command" do
        expected_command = "pyenv exec uv lock --upgrade-package yt-dlp==2025.6.9 " \
                           "--index https://token@example.com/simple " \
                           "--default-index https://another_token@another.com/simple"
        expected_fingerprint = "pyenv exec uv lock --upgrade-package <dependency_name> " \
                               "--index <index> " \
                               "--default-index <default_index>"

        run_update_command

        expect(updater).to have_received(:run_command).with(
          expected_command,
          fingerprint: expected_fingerprint,
          env: {}
        )
      end
    end

    context "when dependency version is nil" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "requests",
          version: nil,
          requirements: [{
            file: "pyproject.toml",
            requirement: ">=2.31.0",
            groups: [],
            source: nil
          }],
          previous_requirements: [{
            file: "pyproject.toml",
            requirement: ">=2.31.0",
            groups: [],
            source: nil
          }],
          previous_version: nil,
          package_manager: "uv"
        )
      end

      it "uses only the package name without version constraint" do
        expected_command = "pyenv exec uv lock --upgrade-package requests " \
                           "--index https://token@example.com/simple " \
                           "--default-index https://another_token@another.com/simple"
        expected_fingerprint = "pyenv exec uv lock --upgrade-package <dependency_name> " \
                               "--index <index> " \
                               "--default-index <default_index>"

        run_update_command

        expect(updater).to have_received(:run_command).with(
          expected_command,
          fingerprint: expected_fingerprint,
          env: {}
        )
      end
    end

    context "with a target requirement" do
      let(:target_requirement) { ">=2.19.0,<=2.20.0" }

      it "constrains the package upgrade" do
        expected_command = "pyenv exec uv lock --upgrade-package requests>=2.19.0,<=2.20.0 " \
                           "--index https://token@example.com/simple " \
                           "--default-index https://another_token@another.com/simple"

        run_update_command

        expect(updater).to have_received(:run_command).with(
          expected_command,
          fingerprint: anything,
          env: {}
        )
      end
    end

    context "with setuptools-scm dynamic versioning" do
      let(:pyproject_content) { fixture("pyproject_files", "setuptools_scm_version_file.toml") }
      let(:credentials) { [] }

      it "passes setuptools_scm pretend version env vars to run_command" do
        run_update_command

        expect(updater).to have_received(:run_command).with(
          anything,
          fingerprint: anything,
          env: hash_including(
            "SETUPTOOLS_SCM_PRETEND_VERSION_FOR_TOGGLE_DISPLAY_INPUT" => "0.0.0"
          )
        )
      end
    end

    context "with package name containing hyphens using dynamic versioning" do
      let(:pyproject_content) do
        <<~TOML
          [project]
          name = "my-awesome-package"
          dynamic = ["version"]

          [tool.setuptools_scm]
          version_file = "src/_version.py"
          fallback_version = "1.2.3"
        TOML
      end
      let(:credentials) { [] }

      it "replaces hyphens with underscores in env var name" do
        run_update_command

        expect(updater).to have_received(:run_command).with(
          anything,
          fingerprint: anything,
          env: hash_including(
            "SETUPTOOLS_SCM_PRETEND_VERSION_FOR_MY_AWESOME_PACKAGE" => "1.2.3"
          )
        )
      end
    end

    context "with package name containing dots using dynamic versioning" do
      let(:pyproject_content) do
        <<~TOML
          [project]
          name = "namespace.sub.package"
          dynamic = ["version"]

          [tool.setuptools_scm]
          version_file = "src/_version.py"
          fallback_version = "2.0.0"
        TOML
      end
      let(:credentials) { [] }

      it "replaces dots with underscores in env var name" do
        run_update_command

        expect(updater).to have_received(:run_command).with(
          anything,
          fingerprint: anything,
          env: hash_including(
            "SETUPTOOLS_SCM_PRETEND_VERSION_FOR_NAMESPACE_SUB_PACKAGE" => "2.0.0"
          )
        )
      end
    end

    context "with hatch-vcs dynamic versioning" do
      let(:pyproject_content) { fixture("pyproject_files", "hatch_vcs_build_hook.toml") }
      let(:credentials) { [] }

      it "passes setuptools_scm pretend version env vars for hatch-vcs packages" do
        run_update_command

        expect(updater).to have_received(:run_command).with(
          anything,
          fingerprint: anything,
          env: hash_including(
            "SETUPTOOLS_SCM_PRETEND_VERSION_FOR_P1" => "10.0.0"
          )
        )
      end
    end

    context "with no fallback version in dynamic versioning config" do
      let(:pyproject_content) do
        <<~TOML
          [project]
          name = "no-fallback"
          dynamic = ["version"]

          [tool.setuptools_scm]
          version_file = "src/_version.py"
        TOML
      end
      let(:credentials) { [] }

      it "uses default version 0.0.0" do
        run_update_command

        expect(updater).to have_received(:run_command).with(
          anything,
          fingerprint: anything,
          env: hash_including(
            "SETUPTOOLS_SCM_PRETEND_VERSION_FOR_NO_FALLBACK" => "0.0.0"
          )
        )
      end
    end

    context "with workspace members using dynamic versioning" do
      let(:pyproject_content) { fixture("pyproject_files", "uv_simple.toml") }
      let(:member_pyproject) do
        Dependabot::DependencyFile.new(
          name: "packages/subpkg/pyproject.toml",
          content: <<~TOML
            [project]
            name = "sub-package"
            dynamic = ["version"]

            [tool.setuptools_scm]
            version_file = "src/_version.py"
            fallback_version = "3.0.0"
          TOML
        )
      end
      let(:dependency_files) { [pyproject_file, lockfile, member_pyproject] }
      let(:credentials) { [] }

      it "includes env vars for workspace members" do
        run_update_command

        expect(updater).to have_received(:run_command).with(
          anything,
          fingerprint: anything,
          env: hash_including(
            "SETUPTOOLS_SCM_PRETEND_VERSION_FOR_SUB_PACKAGE" => "3.0.0"
          )
        )
      end
    end
  end

  describe "#write_temporary_dependency_files" do
    subject(:write_temporary_dependency_files) do
      updater.send(:write_temporary_dependency_files, "sanitized root pyproject")
    end

    let(:pyproject_content) do
      <<~TOML
        [project]
        name = "workspace-root"
        version = "0.1.0"
        dependencies = ["my-package"]
      TOML
    end

    let(:workspace_member_pyproject) do
      Dependabot::DependencyFile.new(
        name: "packages/my-package/pyproject.toml",
        support_file: true,
        content: <<~TOML
          [project]
          name = "my-package"
          version = "0.1.0"
          dependencies = [
            "click>=8.1.0",
          ]
        TOML
      )
    end

    let(:dependency_files) { [pyproject_file, lockfile, workspace_member_pyproject] }

    let(:dependency) do
      Dependabot::Dependency.new(
        name: "click",
        version: "8.2.0",
        requirements: [{
          file: "packages/my-package/pyproject.toml",
          requirement: ">=8.2.0",
          groups: [],
          source: nil
        }],
        previous_requirements: [{
          file: "packages/my-package/pyproject.toml",
          requirement: ">=8.1.0",
          groups: [],
          source: nil
        }],
        previous_version: "8.1.0",
        package_manager: "uv"
      )
    end

    before do
      allow(FileUtils).to receive(:mkdir_p)
      allow(File).to receive(:write)
      allow(updater).to receive(:ensure_version_file_directories)
    end

    it "writes updated workspace member manifests into the temporary repo" do
      write_temporary_dependency_files

      expect(File).to have_received(:write).with("pyproject.toml", "sanitized root pyproject")
      expect(File).to have_received(:write).with(
        "packages/my-package/pyproject.toml",
        include('"click>=8.2.0"')
      )
      expect(File).to have_received(:write).with("uv.lock", lockfile_content)
    end
  end

  describe "#replace_dep" do
    subject(:replace_dep) do
      updater.send(
        :replace_dep,
        dependency,
        content,
        Dependabot::DependencyRequirement.create(new_req),
        Dependabot::DependencyRequirement.create(old_req)
      )
    end

    let(:content) do
      <<~TOML
        [project]
        name = "myproject"
        dependencies = [
            "fastapi>=0.115.12,<0.116",
            "uvicorn>=0.34.0,<0.35",
        ]
      TOML
    end

    let(:dependency) do
      Dependabot::Dependency.new(
        name: "fastapi",
        version: "0.115.12",
        requirements: [{
          file: "pyproject.toml",
          requirement: ">=0.115.12,<0.122",
          groups: [],
          source: nil
        }],
        previous_requirements: [{
          file: "pyproject.toml",
          requirement: ">=0.115.12,<0.116",
          groups: [],
          source: nil
        }],
        previous_version: "0.115.12",
        package_manager: "uv"
      )
    end

    let(:new_req) { { requirement: ">=0.115.12,<0.122" } }
    let(:old_req) { { requirement: ">=0.115.12,<0.116" } }

    it "replaces the requirement with the new version" do
      result = replace_dep
      expect(result).to include('"fastapi>=0.115.12,<0.122"')
      expect(result).not_to include('"fastapi>=0.115.12,<0.116"')
    end

    it "preserves other dependencies" do
      result = replace_dep
      expect(result).to include('"uvicorn>=0.34.0,<0.35"')
    end

    context "when operators are in different order" do
      let(:old_req) { { requirement: "<0.116,>=0.115.12" } }

      it "still matches and replaces correctly" do
        result = replace_dep
        expect(result).to include('"fastapi>=0.115.12,<0.122"')
        expect(result).not_to include('"fastapi>=0.115.12,<0.116"')
      end
    end

    context "when there are multiple dependencies with the same name" do
      let(:content) do
        <<~TOML
          [project]
          dependencies = [
              "fastapi>=0.100.0,<0.101",
          ]

          [dependency-groups]
          dev = [
              "fastapi>=0.115.12,<0.116",
          ]
        TOML
      end

      it "only replaces the matching version" do
        result = replace_dep
        expect(result).to include('"fastapi>=0.100.0,<0.101"')
        expect(result).to include('"fastapi>=0.115.12,<0.122"')
        expect(result).not_to include('"fastapi>=0.115.12,<0.116"')
      end
    end

    context "with exact version (==)" do
      let(:content) do
        <<~TOML
          [project]
          dependencies = [
              "fastapi==0.115.12",
          ]
        TOML
      end

      let(:new_req) { { requirement: "==0.122.0" } }
      let(:old_req) { { requirement: "==0.115.12" } }

      it "replaces the exact version" do
        result = replace_dep
        expect(result).to include('"fastapi==0.122.0"')
        expect(result).not_to include('"fastapi==0.115.12"')
      end
    end

    context "with tilde requirement (~=)" do
      let(:content) do
        <<~TOML
          [project]
          dependencies = [
              "fastapi~=0.115.0",
          ]
        TOML
      end

      let(:new_req) { { requirement: "~=0.122.0" } }
      let(:old_req) { { requirement: "~=0.115.0" } }

      it "replaces the tilde requirement" do
        result = replace_dep
        expect(result).to include('"fastapi~=0.122.0"')
        expect(result).not_to include('"fastapi~=0.115.0"')
      end
    end

    context "with single quotes" do
      let(:content) do
        <<~TOML
          [project]
          dependencies = [
              'fastapi>=0.115.12,<0.116',
          ]
        TOML
      end

      it "preserves single quotes" do
        result = replace_dep
        expect(result).to include("'fastapi>=0.115.12,<0.122'")
        expect(result).not_to include("'fastapi>=0.115.12,<0.116'")
      end
    end

    context "with package names containing dots, underscores, or hyphens (PyPI name normalization)" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "ruamel-yaml",
          version: "0.18.6",
          requirements: [{
            file: "pyproject.toml",
            requirement: ">=0.18.6,<0.20",
            groups: [],
            source: nil
          }],
          previous_requirements: [{
            file: "pyproject.toml",
            requirement: ">=0.18.6,<0.19",
            groups: [],
            source: nil
          }],
          previous_version: "0.18.6",
          package_manager: "uv"
        )
      end

      let(:new_req) { { requirement: ">=0.18.6,<0.20" } }
      let(:old_req) { { requirement: ">=0.18.6,<0.19" } }

      context "when package name uses dots" do
        let(:content) do
          <<~TOML
            [project]
            dependencies = [
                "ruamel.yaml>=0.18.6,<0.19",
            ]
          TOML
        end

        it "replaces the requirement correctly" do
          result = replace_dep
          expect(result).to include('"ruamel.yaml>=0.18.6,<0.20"')
          expect(result).not_to include('"ruamel.yaml>=0.18.6,<0.19"')
        end
      end

      context "when dependency name uses hyphens and file uses hyphens" do
        let(:content) do
          <<~TOML
            [project]
            dependencies = [
                "ruamel-yaml>=0.18.6,<0.19",
            ]
          TOML
        end

        it "still matches and replaces the requirement correctly" do
          result = replace_dep
          expect(result).to include('"ruamel-yaml>=0.18.6,<0.20"')
          expect(result).not_to include('"ruamel-yaml>=0.18.6,<0.19"')
        end
      end

      context "when dependency name uses hyphens but file uses underscores" do
        let(:content) do
          <<~TOML
            [project]
            dependencies = [
                "ruamel_yaml>=0.18.6,<0.19",
            ]
          TOML
        end

        it "still matches and replaces the requirement correctly" do
          result = replace_dep
          expect(result).to include('"ruamel_yaml>=0.18.6,<0.20"')
          expect(result).not_to include('"ruamel_yaml>=0.18.6,<0.19"')
        end
      end

      context "with exact version (==)" do
        let(:content) do
          <<~TOML
            [project]
            dependencies = [
                "ruamel.yaml==0.18.6",
            ]
          TOML
        end

        let(:new_req) { { requirement: "==0.20.0" } }
        let(:old_req) { { requirement: "==0.18.6" } }

        it "replaces the exact version" do
          result = replace_dep
          expect(result).to include('"ruamel.yaml==0.20.0"')
          expect(result).not_to include('"ruamel.yaml==0.18.6"')
        end
      end
    end

    context "with extras that have spaces in source file" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "aws-lambda-powertools[aws-sdk,tracer]",
          version: "3.25.0",
          requirements: [{
            file: "pyproject.toml",
            requirement: "~=3.25.0",
            groups: [],
            source: nil
          }],
          previous_requirements: [{
            file: "pyproject.toml",
            requirement: "~=3.24.0",
            groups: [],
            source: nil
          }],
          previous_version: "3.24.0",
          package_manager: "uv"
        )
      end

      let(:new_req) { { requirement: "~=3.25.0" } }
      let(:old_req) { { requirement: "~=3.24.0" } }

      let(:content) do
        <<~TOML
          [project]
          dependencies = [
              "aws-lambda-powertools[aws-sdk, tracer]~=3.24.0",
          ]
        TOML
      end

      it "matches extras despite spaces in source" do
        result = replace_dep
        expect(result).to include('"aws-lambda-powertools[aws-sdk, tracer]~=3.25.0"')
        expect(result).not_to include("~=3.24.0")
      end
    end

    context "with extras in non-alphabetical order in source file" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "aws-lambda-powertools[aws-sdk,tracer]",
          version: "3.25.0",
          requirements: [{
            file: "pyproject.toml",
            requirement: "~=3.25.0",
            groups: [],
            source: nil
          }],
          previous_requirements: [{
            file: "pyproject.toml",
            requirement: "~=3.24.0",
            groups: [],
            source: nil
          }],
          previous_version: "3.24.0",
          package_manager: "uv"
        )
      end

      let(:new_req) { { requirement: "~=3.25.0" } }
      let(:old_req) { { requirement: "~=3.24.0" } }

      let(:content) do
        <<~TOML
          [project]
          dependencies = [
              "aws-lambda-powertools[tracer, aws-sdk]~=3.24.0",
          ]
        TOML
      end

      it "matches extras regardless of order" do
        result = replace_dep
        expect(result).to include('"aws-lambda-powertools[tracer, aws-sdk]~=3.25.0"')
        expect(result).not_to include("~=3.24.0")
      end
    end

    context "with extras matching exactly (no spaces, alphabetical)" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "aws-lambda-powertools[aws-sdk,tracer]",
          version: "3.25.0",
          requirements: [{
            file: "pyproject.toml",
            requirement: "~=3.25.0",
            groups: [],
            source: nil
          }],
          previous_requirements: [{
            file: "pyproject.toml",
            requirement: "~=3.24.0",
            groups: [],
            source: nil
          }],
          previous_version: "3.24.0",
          package_manager: "uv"
        )
      end

      let(:new_req) { { requirement: "~=3.25.0" } }
      let(:old_req) { { requirement: "~=3.24.0" } }

      let(:content) do
        <<~TOML
          [project]
          dependencies = [
              "aws-lambda-powertools[aws-sdk,tracer]~=3.24.0",
          ]
        TOML
      end

      it "still works when extras match exactly" do
        result = replace_dep
        expect(result).to include('"aws-lambda-powertools[aws-sdk,tracer]~=3.25.0"')
        expect(result).not_to include("~=3.24.0")
      end
    end
  end

  describe "#requirements_match?" do
    subject(:requirements_match) { updater.send(:requirements_match?, req1, req2) }

    context "when requirements are identical" do
      let(:req1) { ">=0.115.12,<0.116" }
      let(:req2) { ">=0.115.12,<0.116" }

      it "returns true" do
        expect(requirements_match).to be true
      end
    end

    context "when requirements have operators in different order" do
      let(:req1) { ">=0.115.12,<0.116" }
      let(:req2) { "<0.116,>=0.115.12" }

      it "returns true" do
        expect(requirements_match).to be true
      end
    end

    context "when requirements have different whitespace" do
      let(:req1) { ">=0.115.12,<0.116" }
      let(:req2) { ">=0.115.12, <0.116" }

      it "returns true" do
        expect(requirements_match).to be true
      end
    end

    context "when requirements have three constraints in different order" do
      let(:req1) { ">=1.0.0,<2.0.0,!=1.5.0" }
      let(:req2) { "!=1.5.0,>=1.0.0,<2.0.0" }

      it "returns true" do
        expect(requirements_match).to be true
      end
    end

    context "when requirements are different" do
      let(:req1) { ">=0.115.12,<0.116" }
      let(:req2) { ">=0.115.12,<0.122" }

      it "returns false" do
        expect(requirements_match).to be false
      end
    end

    context "when one requirement is a subset of another" do
      let(:req1) { ">=0.115.12" }
      let(:req2) { ">=0.115.12,<0.116" }

      it "returns false" do
        expect(requirements_match).to be false
      end
    end
  end

  describe "#handle_uv_error" do
    subject(:handle_uv_error) { updater.send(:error_handler).handle_uv_error(error) }

    context "when error contains a dependency conflict pattern" do
      let(:error) do
        Dependabot::SharedHelpers::HelperSubprocessFailed.new(
          message: dependency_conflict_error,
          error_context: {}
        )
      end

      let(:dependency_conflict_error) do
        <<~ERROR
          × No solution found when resolving dependencies:
            ╰─▶ Because pandas==2.3.3 depends on numpy>=1.26.0 and your project depends
                on numpy==1.24.4, we can conclude that pandas==2.3.3 and your project
                are incompatible.
                And because your project depends on pandas==2.3.3, we can conclude that
                your project's requirements are unsatisfiable.
        ERROR
      end

      it "raises UpdateNotPossible with the conflicting dependencies" do
        expect { handle_uv_error }.to raise_error(Dependabot::UpdateNotPossible) do |raised_error|
          expect(raised_error.dependencies).to include("pandas")
          expect(raised_error.dependencies).to include("numpy")
        end
      end
    end

    context "when error contains 'No solution found when resolving dependencies'" do
      let(:error) do
        Dependabot::SharedHelpers::HelperSubprocessFailed.new(
          message: detailed_uv_error,
          error_context: {}
        )
      end

      let(:detailed_uv_error) do
        <<~ERROR
          × No solution found when resolving dependencies:
          ╰─▶ Because package-a>=1.0.0 depends on package-b>=2.0.0
              and package-c<1.0.0 depends on package-b<2.0.0,
              we can conclude that package-a>=1.0.0 and package-c<1.0.0 are incompatible.
              And because your project depends on both package-a>=1.0.0 and package-c<1.0.0,
              we can conclude that your project's requirements are unsatisfiable.
        ERROR
      end

      it "raises DependencyFileNotResolvable with the detailed error message" do
        expect { handle_uv_error }.to raise_error(Dependabot::DependencyFileNotResolvable) do |raised_error|
          expect(raised_error.message).to include("No solution found when resolving dependencies")
          expect(raised_error.message).to include("package-a>=1.0.0 depends on package-b>=2.0.0")
          expect(raised_error.message).to include("your project's requirements are unsatisfiable")
        end
      end
    end

    context "when error contains 'ResolutionImpossible'" do
      let(:error) do
        Dependabot::SharedHelpers::HelperSubprocessFailed.new(
          message: "ResolutionImpossible: Could not find a version that satisfies the requirement requests==99.99.99",
          error_context: {}
        )
      end

      it "raises DependencyFileNotResolvable with the full error message" do
        expect { handle_uv_error }.to raise_error(
          Dependabot::DependencyFileNotResolvable,
          /ResolutionImpossible.*requests==99\.99\.99/
        )
      end
    end

    context "when error contains 'Failed to build'" do
      let(:error) do
        Dependabot::SharedHelpers::HelperSubprocessFailed.new(
          message: failed_build_error,
          error_context: {}
        )
      end

      let(:failed_build_error) do
        <<~ERROR
          × Failed to build `some-package @
          │ file://dependabot_tmp_dir`
          ├─▶ The build backend returned an error
          ╰─▶ setuptools-scm was unable to detect version for dependabot_tmp_dir.
              Make sure you're either building from a fully intact git repository.
        ERROR
      end

      it "raises DependencyFileNotResolvable with the detailed error message" do
        expect { handle_uv_error }.to raise_error(Dependabot::DependencyFileNotResolvable) do |raised_error|
          expect(raised_error.message).to include("Failed to build")
          expect(raised_error.message).to include("setuptools-scm was unable to detect version")
          expect(raised_error.message).to include("Make sure you're either building from a fully intact git repository")
        end
      end
    end

    context "when error contains a uv required-version mismatch" do
      let(:error) do
        Dependabot::SharedHelpers::HelperSubprocessFailed.new(
          message: "error: Required uv version `==0.9.11` does not match the running version `0.9.18`. " \
                   "Update `uv` by running `uv self update 0.9.11`.",
          error_context: {}
        )
      end

      it "raises ToolVersionNotSupported with the required and running versions" do
        expect { handle_uv_error }.to raise_error(Dependabot::ToolVersionNotSupported) do |raised_error|
          expect(raised_error.tool_name).to eq("uv")
          expect(raised_error.detected_version).to eq("==0.9.11")
          expect(raised_error.supported_versions).to eq("0.9.18")
        end
      end
    end
  end
end
