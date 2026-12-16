# typed: false
# Sorbet cannot resolve the child-context updated_lockfile_content fixture. https://srb.help/7003
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/python/pipenv_runner"
require "dependabot/python/language_version_manager"
require "fileutils"
require "open3"
require "tmpdir"

RSpec.describe Dependabot::Python::PipenvRunner do
  let(:runner) do
    described_class.new(
      dependency: dependency,
      lockfile: lockfile,
      language_version_manager: language_version_manager,
      dependency_files: dependency_files,
      repo_contents_path: repo_contents_path,
      credentials: credentials
    )
  end

  let(:language_version_manager) do
    instance_double(
      Dependabot::Python::LanguageVersionManager,
      python_major_minor: "3.11",
      install_required_python: nil
    )
  end

  let(:dependency) do
    Dependabot::Dependency.new(
      name: "requests",
      version: "2.18.0",
      requirements: requirements,
      package_manager: "pip"
    )
  end

  let(:requirements) do
    [{
      file: "Pipfile",
      requirement: "==2.18.0",
      groups: ["default"],
      source: nil
    }]
  end

  let(:lockfile) do
    Dependabot::DependencyFile.new(
      name: "Pipfile.lock",
      content: lockfile_content
    )
  end

  let(:lockfile_content) do
    JSON.generate(
      {
        "default" => {
          "requests" => { "version" => "==2.18.0" }
        },
        "develop" => {}
      }
    )
  end

  let(:dependency_files) { nil }
  let(:repo_contents_path) { nil }
  let(:credentials) { [] }

  describe "#run_upgrade" do
    let(:requirements) { [] }
    let(:lockfile_content) do
      JSON.generate(
        "default" => { "requests" => { "version" => "==2.19.0" } },
        "develop" => { "requests" => { "version" => "==2.18.0" } }
      )
    end

    before do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_return("")
    end

    it "upgrades the section containing the dependency's current version" do
      runner.run_upgrade("==2.19.0")

      expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
        .with("pyenv exec pipenv upgrade --verbose requests==2.19.0 --dev", anything)
    end

    context "when the dependency is locked to a non-default index" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "test-mybug",
          version: "0.0.1",
          requirements: [{
            file: "Pipfile",
            requirement: "*",
            groups: ["default"],
            source: nil
          }],
          package_manager: "pip"
        )
      end
      let(:dependency_files) { [pipfile, lockfile] }
      let(:pipfile) do
        Dependabot::DependencyFile.new(
          name: "Pipfile",
          content: <<~PIPFILE
            [[source]]
            url = "https://pypi.org/simple"
            verify_ssl = true
            name = "pypi"

            [[source]]
            url = "https://test.pypi.org/simple/"
            verify_ssl = true
            name = "testpypi"

            [packages]
            django = "*"
            test-mybug = {version = "*", index = "testpypi"}
          PIPFILE
        )
      end
      let(:lockfile_content) do
        JSON.generate(
          {
            "_meta" => {
              "sources" => [
                { "name" => "pypi", "url" => "https://pypi.org/simple", "verify_ssl" => true },
                { "name" => "testpypi", "url" => "https://test.pypi.org/simple/", "verify_ssl" => true }
              ]
            },
            "default" => { "test-mybug" => { "version" => "==0.0.1", "index" => "testpypi" } },
            "develop" => {}
          }
        )
      end

      it "passes the declared index when upgrading the package" do
        runner.run_upgrade("==0.0.2")

        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
          .with(
            ["pyenv", "exec", "pipenv", "upgrade", "--verbose", "--index", "testpypi", "test-mybug==0.0.2"],
            anything
          )
      end

      context "when the Pipfile has environment credentials and the credential URL has userinfo" do
        let(:credentials) do
          [Dependabot::Credential.new(
            "type" => "python_index",
            "index-url" => "https://user:password@packages.example/private/simple"
          )]
        end
        let(:pipfile) do
          Dependabot::DependencyFile.new(
            name: "Pipfile",
            content: <<~PIPFILE
              [[source]]
              name = "private"
              url = "https://${USER}:${PASS}@packages.example/private/simple"

              [packages]
              test-mybug = {version = "*", index = "private"}
            PIPFILE
          )
        end

        it "keeps the configured source name when upgrading" do
          runner.run_upgrade("==0.0.2")

          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
            .with(
              [
                "pyenv", "exec", "pipenv", "upgrade", "--verbose",
                "--index", "private", "test-mybug==0.0.2"
              ],
              anything
            )
        end
      end

      context "when the source is removed during credential preparation" do
        let(:credentials) do
          [Dependabot::Credential.new(
            "type" => "python_index",
            "index-url" => "https://packages.example/private/simple",
            "token" => "user:secret"
          )]
        end
        let(:pipfile) do
          Dependabot::DependencyFile.new(
            name: "Pipfile",
            content: <<~PIPFILE
              [[source]]
              name = "private"
              url = "https://packages.example/${PRIVATE_PATH}/simple"

              [packages]
              test-mybug = {version = "*", index = "private"}
            PIPFILE
          )
        end
        let(:lockfile_content) do
          JSON.generate(
            "_meta" => {
              "sources" => [{ "name" => "private", "url" => "https://packages.example/${PRIVATE_PATH}/simple" }]
            },
            "default" => { "test-mybug" => { "version" => "==0.0.1", "index" => "private" } }
          )
        end

        it "does not pass the missing direct dependency index" do
          runner.run_upgrade("==0.0.2")

          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
            .with("pyenv exec pipenv upgrade --verbose test-mybug==0.0.2", anything)
        end

        context "with a transitive dependency" do
          let(:requirements) { [] }
          let(:dependency) do
            Dependabot::Dependency.new(name: "test-mybug", version: "0.0.1", requirements: [], package_manager: "pip")
          end
          let(:pipfile) do
            Dependabot::DependencyFile.new(
              name: "Pipfile",
              content: <<~PIPFILE
                [[source]]
                name = "private"
                url = "https://packages.example/${PRIVATE_PATH}/simple"

                [packages]
                requests = "*"
              PIPFILE
            )
          end

          it "does not pass the missing lockfile index" do
            runner.run_upgrade("==0.0.2")

            expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
              .with("pyenv exec pipenv upgrade --verbose test-mybug==0.0.2", anything)
          end
        end
      end

      context "with a transitive dependency whose lockfile name is normalized" do
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "python-decouple",
            version: "3.1",
            requirements: [],
            package_manager: "pip",
            metadata: { original_name: "python_decouple" }
          )
        end
        let(:dependency_files) { [pipfile, lockfile] }
        let(:pipfile) do
          Dependabot::DependencyFile.new(
            name: "Pipfile",
            content: <<~PIPFILE
              [[source]]
              url = "https://test.pypi.org/simple/"
              verify_ssl = true
              name = "testpypi"

              [packages]
              requests = "*"
            PIPFILE
          )
        end
        let(:lockfile_content) do
          JSON.generate(
            "_meta" => {
              "sources" => [
                { "name" => "testpypi", "url" => "https://test.pypi.org/simple/" }
              ]
            },
            "default" => { "python-decouple" => { "version" => "==3.1", "index" => "testpypi" } }
          )
        end

        it "selects the section and index using the normalized name" do
          runner.run_upgrade("==3.2")

          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
            .with(
              ["pyenv", "exec", "pipenv", "upgrade", "--verbose", "--index", "testpypi", "python_decouple==3.2"],
              anything
            )
        end

        context "when the lockfile index has been renamed in the Pipfile" do
          let(:pipfile) do
            Dependabot::DependencyFile.new(
              name: "Pipfile",
              content: <<~PIPFILE
                [[source]]
                url = "https://test.pypi.org/simple/"
                verify_ssl = true
                name = "renamed-testpypi"

                [packages]
                requests = "*"
              PIPFILE
            )
          end
          let(:lockfile_content) do
            JSON.generate(
              "_meta" => {
                "sources" => [
                  { "name" => "testpypi", "url" => "https://test.pypi.org/simple/" }
                ]
              },
              "default" => {
                "python-decouple" => { "version" => "==3.1", "index" => "testpypi" }
              }
            )
          end

          it "uses the matching source name from the current Pipfile" do
            runner.run_upgrade("==3.2")

            expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
              .with(
                [
                  "pyenv", "exec", "pipenv", "upgrade", "--verbose",
                  "--index", "renamed-testpypi", "python_decouple==3.2"
                ],
                anything
              )
          end

          context "when the lockfile and Pipfile URLs have different userinfo" do
            let(:pipfile) do
              Dependabot::DependencyFile.new(
                name: "Pipfile",
                content: <<~PIPFILE
                  [[source]]
                  url = "https://pipfile-user:pipfile-password@test.pypi.org/simple/"
                  verify_ssl = true
                  name = "renamed-testpypi"

                  [packages]
                  requests = "*"
                PIPFILE
              )
            end
            let(:lockfile_content) do
              JSON.generate(
                "_meta" => {
                  "sources" => [
                    { "name" => "testpypi", "url" => "https://lock-user:lock-password@test.pypi.org/simple/" }
                  ]
                },
                "default" => {
                  "python-decouple" => { "version" => "==3.1", "index" => "testpypi" }
                }
              )
            end

            it "uses the renamed source despite differing userinfo" do
              runner.run_upgrade("==3.2")

              expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
                .with(
                  [
                    "pyenv", "exec", "pipenv", "upgrade", "--verbose",
                    "--index", "renamed-testpypi", "python_decouple==3.2"
                  ],
                  anything
                )
            end
          end
        end

        context "when a renamed source URL differs only by a trailing slash" do
          let(:pipfile) do
            Dependabot::DependencyFile.new(
              name: "Pipfile",
              content: <<~PIPFILE
                [[source]]
                url = "https://packages.example/simple/"
                verify_ssl = true
                name = "renamed"

                [packages]
                requests = "*"
              PIPFILE
            )
          end
          let(:lockfile_content) do
            JSON.generate(
              "_meta" => {
                "sources" => [
                  { "name" => "legacy", "url" => "HTTPS://PACKAGES.EXAMPLE/simple" }
                ]
              },
              "default" => {
                "python-decouple" => { "version" => "==3.1", "index" => "legacy" }
              }
            )
          end

          it "passes the renamed source index to Pipenv" do
            runner.run_upgrade("==3.2")

            expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
              .with(
                [
                  "pyenv", "exec", "pipenv", "upgrade", "--verbose",
                  "--index", "renamed", "python_decouple==3.2"
                ],
                anything
              )
          end
        end

        context "when the original index name is still configured after a URL move" do
          let(:pipfile) do
            Dependabot::DependencyFile.new(
              name: "Pipfile",
              content: <<~PIPFILE
                [[source]]
                url = "https://test.pypi.org/simple/"
                verify_ssl = true
                name = "mirror"

                [[source]]
                url = "https://internal.example/simple/"
                verify_ssl = true
                name = "testpypi"

                [packages]
                requests = "*"
              PIPFILE
            )
          end
          let(:lockfile_content) do
            JSON.generate(
              "_meta" => {
                "sources" => [
                  { "name" => "testpypi", "url" => "https://test.pypi.org/simple/" }
                ]
              },
              "default" => {
                "python-decouple" => { "version" => "==3.1", "index" => "testpypi" }
              }
            )
          end

          it "prefers the configured source name over its previous URL" do
            runner.run_upgrade("==3.2")

            expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
              .with(
                [
                  "pyenv", "exec", "pipenv", "upgrade", "--verbose",
                  "--index", "testpypi", "python_decouple==3.2"
                ],
                anything
              )
          end
        end
      end

      context "when the Pipfile entry has no explicit index" do
        let(:pipfile) { Dependabot::DependencyFile.new(name: "Pipfile", content: "[packages]\ntest-mybug = \"*\"\n") }
        let(:lockfile_content) do
          JSON.generate("default" => { "test-mybug" => { "version" => "==0.0.1", "index" => "stale-index" } })
        end

        it "does not reuse the stale lockfile index" do
          runner.run_upgrade("==0.0.2")

          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
            .with("pyenv exec pipenv upgrade --verbose test-mybug==0.0.2", anything)
        end
      end

      context "without a lockfile" do
        let(:lockfile) { nil }
        let(:dependency_files) { [pipfile] }
        let(:pipfile) do
          Dependabot::DependencyFile.new(
            name: "Pipfile",
            content: <<~PIPFILE
              [[source]]
              url = "https://test.pypi.org/simple/"
              verify_ssl = true
              name = "test pypi"

              [packages]
              test-mybug = {version = "*", index = "test pypi"}
            PIPFILE
          )
        end

        it "preserves the Pipfile index as a single command argument" do
          runner.run_upgrade("==0.0.2")

          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
            .with(
              ["pyenv", "exec", "pipenv", "upgrade", "--verbose", "--index", "test pypi", "test-mybug==0.0.2"],
              anything
            )
        end
      end
    end

    context "when generating updated dependency files" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "requests",
          version: "2.19.0",
          previous_version: "2.18.0",
          requirements: [],
          previous_requirements: [],
          package_manager: "pip"
        )
      end

      it "selects the section using the previous version rather than the target version" do
        runner.run_upgrade("==2.19.0")

        expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
          .with("pyenv exec pipenv upgrade --verbose requests==2.19.0 --dev", anything)
      end
    end

    context "when the pipenv command fails" do
      let(:error) do
        Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: "failed", error_context: {})
      end

      before do
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
          .with(start_with("pyenv exec pipenv upgrade"), anything)
          .and_raise(error)
      end

      it "attaches the command name and index host without the command line" do
        expect { runner.run_upgrade("==2.19.0") }.to raise_error(error)

        context = Dependabot::ErrorReportContext.build(error: error)
        expect(context).to include("command-name" => "pipenv upgrade", "index-hosts" => ["pypi.org"])
        expect(context.values.flatten.join(" ")).not_to include("requests", "--verbose")
      end

      context "when the index is configured only in the Pipfile" do
        let(:dependency_files) do
          [
            Dependabot::DependencyFile.new(
              name: "Pipfile",
              content: "[[source]]\nname = \"internal\"\nurl = \"https://pipfile.example.com/simple\"\n"
            ),
            lockfile
          ]
        end

        it "reports the Pipfile index host" do
          expect { runner.run_upgrade("==2.19.0") }.to raise_error(error)

          expect(Dependabot::ErrorReportContext.build(error: error))
            .to include("index-hosts" => ["pipfile.example.com"])
        end
      end
    end
  end

  describe "#run_upgrade_and_fetch_version" do
    before do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_return("")
      allow(File).to receive(:read).and_call_original
      allow(File).to receive(:read).with("Pipfile.lock").and_return(updated_lockfile_content)
    end

    context "when the lockfile section is a valid Hash" do
      let(:updated_lockfile_content) do
        JSON.generate(
          {
            "default" => {
              "requests" => { "version" => "==2.19.0" }
            }
          }
        )
      end

      it "returns the version" do
        expect(runner.run_upgrade_and_fetch_version(">=2.19.0")).to eq("2.19.0")
      end
    end

    context "when the lockfile section contains a String instead of a Hash" do
      let(:updated_lockfile_content) do
        JSON.generate(
          {
            "default" => "some-string-value",
            "develop" => {}
          }
        )
      end

      it "returns nil instead of raising TypeError" do
        expect(runner.run_upgrade_and_fetch_version(">=2.19.0")).to be_nil
      end
    end

    context "when the lockfile section is nil" do
      let(:updated_lockfile_content) do
        JSON.generate(
          {
            "develop" => {}
          }
        )
      end

      it "returns nil" do
        expect(runner.run_upgrade_and_fetch_version(">=2.19.0")).to be_nil
      end
    end

    context "when the original lockfile section contains a String instead of a Hash" do
      let(:lockfile_content) do
        JSON.generate(
          {
            "default" => "some-string-value",
            "develop" => {}
          }
        )
      end

      let(:updated_lockfile_content) do
        JSON.generate(
          {
            "default" => {
              "requests" => { "version" => "==2.19.0" }
            }
          }
        )
      end

      it "returns the version without trying to read dependency extras from the malformed section" do
        expect(runner.run_upgrade_and_fetch_version(">=2.19.0")).to eq("2.19.0")
      end
    end

    context "when the dependency has no requirements and the original default section is malformed" do
      let(:requirements) { [] }

      let(:lockfile_content) do
        JSON.generate(
          {
            "default" => "some-string-value",
            "develop" => {
              "requests" => { "version" => "==2.18.0" }
            }
          }
        )
      end

      let(:updated_lockfile_content) do
        JSON.generate(
          {
            "default" => "some-string-value",
            "develop" => {
              "requests" => { "version" => "==2.19.0" }
            }
          }
        )
      end

      it "finds the dependency in the valid section" do
        expect(runner.run_upgrade_and_fetch_version(">=2.19.0")).to eq("2.19.0")
      end
    end

    context "when the dependency has no requirements and no valid section contains it" do
      let(:requirements) { [] }

      let(:lockfile_content) do
        JSON.generate(
          {
            "default" => "some-string-value",
            "develop" => []
          }
        )
      end

      let(:updated_lockfile_content) do
        JSON.generate(
          {
            "default" => "some-string-value",
            "develop" => []
          }
        )
      end

      it "returns nil" do
        expect(runner.run_upgrade_and_fetch_version(">=2.19.0")).to be_nil
      end
    end
  end

  describe "custom-index resolution integration" do
    def build_wheel(directory, package_name, package_version)
      wheel_directory = File.join(directory, "internal", "packages")
      build_directory = File.join(directory, "build")
      FileUtils.mkdir_p(wheel_directory)
      FileUtils.mkdir_p(build_directory)
      File.write(
        File.join(build_directory, "setup.py"),
        "from setuptools import setup\n" \
        "setup(name=\"#{package_name}\", version=\"#{package_version}\", " \
        "py_modules=[\"dependabot_local_index_probe\"])\n"
      )
      File.write(File.join(build_directory, "dependabot_local_index_probe.py"), "__version__ = \"1.0.0\"\n")

      _stdout, stderr, status = Open3.capture3(
        "pyenv",
        "exec",
        "python",
        "-m",
        "pip",
        "wheel",
        "--no-index",
        "--disable-pip-version-check",
        "--no-deps",
        "--no-build-isolation",
        "--wheel-dir",
        wheel_directory,
        build_directory
      )
      expect(status).to be_success, stderr

      Dir.glob(File.join(wheel_directory, "*.whl")).fetch(0)
    end

    def configure_local_indexes(directory, package_name, wheel_path)
      package_root = File.join(directory, "internal")
      default_index = File.join(directory, "default", "simple", package_name)
      internal_index = File.join(package_root, "simple", package_name)
      FileUtils.mkdir_p(default_index)
      FileUtils.mkdir_p(internal_index)
      File.write(File.join(default_index, "index.html"), "<html></html>")
      File.write(
        File.join(internal_index, "index.html"),
        "<a href=\"../../packages/#{File.basename(wheel_path)}\">#{File.basename(wheel_path)}</a>"
      )

      [
        "file://#{File.join(directory, 'default', 'simple')}",
        "file://#{File.join(package_root, 'simple')}"
      ]
    end

    it "locks a package available only from a non-default source" do
      package_name = "dependabot-local-index-probe"
      package_version = "1.0.0"
      updated_lockfile_content = nil
      local_language_version_manager = instance_double(
        Dependabot::Python::LanguageVersionManager,
        python_major_minor: "3.15",
        install_required_python: nil
      )

      Dir.mktmpdir("pipenv-local-index") do |directory|
        wheel_path = build_wheel(directory, package_name, package_version)
        default_source_url, internal_source_url = configure_local_indexes(directory, package_name, wheel_path)

        pipfile = <<~PIPFILE
          [[source]]
          url = "#{default_source_url}"
          verify_ssl = true
          name = "pypi"

          [[source]]
          url = "#{internal_source_url}"
          verify_ssl = true
          name = "internal"

          [packages]
          #{package_name} = {version = "*", index = "internal"}

          [requires]
          python_version = "3.15"
        PIPFILE
        source_metadata = [
          { "name" => "pypi", "url" => default_source_url, "verify_ssl" => true },
          { "name" => "internal", "url" => internal_source_url, "verify_ssl" => true }
        ]
        files = [
          Dependabot::DependencyFile.new(name: "Pipfile", content: pipfile),
          Dependabot::DependencyFile.new(
            name: "Pipfile.lock",
            content: JSON.generate(
              "_meta" => { "sources" => source_metadata },
              "default" => { package_name => { "version" => "==0.9.0", "index" => "internal" } },
              "develop" => {}
            )
          )
        ]
        local_dependency = Dependabot::Dependency.new(
          name: package_name,
          version: "0.9.0",
          requirements: [{ file: "Pipfile", requirement: "*", groups: ["default"], source: nil }],
          package_manager: "pip"
        )
        local_runner = described_class.new(
          dependency: local_dependency,
          lockfile: files.last,
          language_version_manager: local_language_version_manager,
          dependency_files: files
        )

        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_call_original
        allow(File).to receive(:read).and_wrap_original do |read, path, *args|
          content = read.call(path, *args)
          updated_lockfile_content = content if path == "Pipfile.lock"
          content
        end

        Dependabot::SharedHelpers.in_a_temporary_directory("/") do
          files.each { |file| File.write(file.name, file.content) }
          expect(local_runner.run_upgrade_and_fetch_version("==#{package_version}")).to eq(package_version)
          locked_package = JSON.parse(updated_lockfile_content).dig("default", package_name)
          expect(locked_package).to include("version" => "==#{package_version}", "index" => "internal")
        end
      end
    end
  end

  describe "#run_pipenv_graph" do
    context "when the repository contains a local path dependency" do
      let(:repo_contents_path) { Dir.mktmpdir }
      let(:commands) { [] }
      let(:python_version) { "3.10" }
      let(:dependency_files) do
        [
          Dependabot::DependencyFile.new(
            name: "Pipfile",
            content: "[packages]\nlocal-package = {path = \"./local-package\"}\n",
            directory: "/project"
          ),
          Dependabot::DependencyFile.new(
            name: "Pipfile.lock",
            content: "{}",
            directory: "/project"
          ),
          Dependabot::DependencyFile.new(
            name: ".python-version",
            content: "3.9\n",
            directory: "/project"
          )
        ]
      end

      before do
        FileUtils.mkdir_p(File.join(repo_contents_path, "project", "local-package"))
        File.write(File.join(repo_contents_path, "project", "local-package", "setup.py"), "")
        File.write(File.join(repo_contents_path, "project", ".python-version"), "3.9\n")
        allow(language_version_manager).to receive(:python_major_minor).and_return(python_version)
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |command, **_options|
          commands << [command, Dir.pwd]
          next "" if command.start_with?("git ")

          command.include?("pipenv graph") ? "[]" : ""
        end
      end

      after do
        FileUtils.rm_rf(repo_contents_path)
      end

      it "runs Pipenv from the checked out repository" do
        expect(runner.run_pipenv_graph).to eq("[]")
        pipenv_commands = commands.reject { |command, _directory| command.start_with?("git ") }

        expect(pipenv_commands.map(&:last)).to all(eq(File.join(repo_contents_path, "project")))
        expect(File).to exist(File.join(repo_contents_path, "project", "local-package", "setup.py"))
        expect(File.read(File.join(repo_contents_path, "project", ".python-version"))).to eq(python_version)
      end
    end
  end
end
