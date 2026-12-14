# typed: false
# Sorbet cannot resolve child-context compile options and content. https://srb.help/7003
# frozen_string_literal: true

require "spec_helper"
require "shellwords"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/uv/file_updater/compile_file_updater"
require "dependabot/shared_helpers"

RSpec.describe Dependabot::Uv::FileUpdater::CompileFileUpdater do
  let(:updater) do
    described_class.new(
      dependency_files: dependency_files,
      dependencies: [dependency],
      credentials: credentials
    )
  end
  let(:dependency_files) { [manifest_file, generated_file] }
  let(:manifest_file) do
    Dependabot::DependencyFile.new(
      name: "requirements/test.in",
      content: fixture("pip_compile_files", manifest_fixture_name)
    )
  end
  let(:generated_file) do
    Dependabot::DependencyFile.new(
      name: "requirements/test.txt",
      content: fixture("requirements", generated_fixture_name)
    )
  end
  let(:manifest_fixture_name) { "unpinned.in" }
  let(:generated_fixture_name) { "uv_pip_compile_unpinned.txt" }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: dependency_version,
      previous_version: dependency_previous_version,
      requirements: dependency_requirements,
      previous_requirements: dependency_previous_requirements,
      package_manager: "uv"
    )
  end
  let(:dependency_name) { "attrs" }
  let(:dependency_version) { "18.1.0" }
  let(:dependency_previous_version) { "17.3.0" }
  let(:dependency_requirements) do
    [{
      file: "requirements/test.in",
      requirement: nil,
      groups: [],
      source: nil
    }]
  end
  let(:dependency_previous_requirements) do
    [{
      file: "requirements/test.in",
      requirement: nil,
      groups: [],
      source: nil
    }]
  end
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
  let(:tmp_path) { Dependabot::Utils::BUMP_TMP_DIR_PATH }

  before { FileUtils.mkdir_p(tmp_path) }

  describe "#updated_dependency_files" do
    subject(:updated_files) { updater.updated_dependency_files }

    context "when updating coupled dependencies" do
      let(:dependency_files) { [pydantic_manifest, pydantic_compiled, core_manifest, core_compiled] }
      let(:updater) do
        described_class.new(
          dependency_files: dependency_files,
          dependencies: [pydantic_update, core_update],
          credentials: credentials
        )
      end
      let(:pydantic_manifest) do
        Dependabot::DependencyFile.new(name: "requirements/pydantic.in", content: "pydantic==2.13.5\n")
      end
      let(:pydantic_compiled) do
        Dependabot::DependencyFile.new(name: "requirements/pydantic.txt", content: "pydantic==2.13.5\n")
      end
      let(:core_manifest) do
        Dependabot::DependencyFile.new(name: "requirements/core.in", content: "pydantic-core==2.46.5\n")
      end
      let(:core_compiled) do
        Dependabot::DependencyFile.new(name: "requirements/core.txt", content: "pydantic-core==2.46.5\n")
      end
      let(:pydantic_update) do
        Dependabot::Dependency.new(
          name: "pydantic",
          version: "2.14.4",
          previous_version: "2.13.5",
          requirements: [{
            file: "requirements/pydantic.in", requirement: "==2.14.4", groups: [], source: nil
          }],
          previous_requirements: [{
            file: "requirements/pydantic.in", requirement: "==2.13.5", groups: [], source: nil
          }],
          package_manager: "uv"
        )
      end
      let(:core_update) do
        Dependabot::Dependency.new(
          name: "pydantic-core",
          version: "2.50.5",
          previous_version: "2.46.5",
          requirements: [{
            file: "requirements/core.in", requirement: "==2.50.5", groups: [], source: nil
          }],
          previous_requirements: [{
            file: "requirements/core.in", requirement: "==2.46.5", groups: [], source: nil
          }],
          package_manager: "uv"
        )
      end
      let(:compile_attempts) { [] }

      before do
        language_manager = instance_double(
          Dependabot::Uv::LanguageVersionManager,
          install_required_python: nil,
          python_major_minor: "3.11"
        )
        allow(updater).to receive(:language_version_manager).and_return(language_manager)
        allow(updater).to receive(:run_uv_compile_command) do |command, **_kwargs|
          compile_attempts << [
            File.read("requirements/pydantic.in"),
            File.read("requirements/core.in"),
            Shellwords.split(command)
          ]

          if command.include?("requirements/pydantic.in")
            File.write("requirements/pydantic.txt", "pydantic==2.14.4\n")
          else
            File.write("requirements/core.txt", "pydantic-core==2.50.5\n")
          end
        end
      end

      it "stages all pins and recompiles each affected consumer with the selected versions" do
        files = updated_files
        expect(compile_attempts.length).to eq(2)
        expect(compile_attempts.map { |pydantic, core, _args| [pydantic, core] }).to all(
          eq(["pydantic==2.14.4\n", "pydantic-core==2.50.5\n"])
        )
        expect(compile_attempts.map(&:last)).to all(
          include("-P", "pydantic==2.14.4", "-P", "pydantic-core==2.50.5")
        )
        expect(files.map(&:name)).to contain_exactly(
          "requirements/pydantic.in",
          "requirements/pydantic.txt",
          "requirements/core.in",
          "requirements/core.txt"
        )
        expect(files.find { |file| file.name == "requirements/pydantic.txt" }.content)
          .to include("pydantic==2.14.4")
        expect(files.find { |file| file.name == "requirements/core.txt" }.content)
          .to include("pydantic-core==2.50.5")
      end
    end

    context "when a compiled consumer uses a constraints file" do
      let(:dependency_files) { [core_manifest, core_compiled, renamed_output, constraints_file, include_file] }
      let(:updater) do
        described_class.new(
          dependency_files: dependency_files,
          dependencies: [core_update],
          credentials: credentials
        )
      end
      let(:core_manifest) do
        Dependabot::DependencyFile.new(
          name: "requirements/core.in",
          content: "-c nested/pins.txt\npydantic-core>=2.46.5,<3.0\n"
        )
      end
      let(:core_compiled) do
        Dependabot::DependencyFile.new(
          name: "requirements/core.txt",
          content: "pydantic-core==2.46.5\n"
        )
      end
      let(:constraints_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/constraints.txt",
          content: "pydantic-core>=2.46.5,<3.0\n"
        )
      end
      let(:include_file) do
        Dependabot::DependencyFile.new(name: "requirements/nested/pins.txt", content: "-c ../constraints.txt\n")
      end
      let(:renamed_output) do
        Dependabot::DependencyFile.new(
          name: "requirements/prod-lock.txt",
          content: "# uv pip compile --universal --output-file=prod-lock.txt ./core.in\npydantic-core==2.46.5\n"
        )
      end
      let(:core_update) do
        Dependabot::Dependency.new(
          name: "pydantic-core",
          version: "2.50.5",
          previous_version: "2.46.5",
          requirements: [
            { file: "requirements/constraints.txt", requirement: ">=2.50.5,<3.0", groups: [], source: nil }
          ],
          previous_requirements: [
            { file: "requirements/constraints.txt", requirement: ">=2.46.5,<3.0", groups: [], source: nil }
          ],
          package_manager: "uv"
        )
      end
      let(:compile_attempts) { [] }

      before do
        language_manager = instance_double(
          Dependabot::Uv::LanguageVersionManager,
          install_required_python: nil,
          python_major_minor: "3.11"
        )
        allow(updater).to receive(:language_version_manager).and_return(language_manager)
        allow(updater).to receive(:run_uv_compile_command) do |command, **_kwargs|
          option = Shellwords.split(command).find { |arg| arg.start_with?("--output-file=") }
          output = option.delete_prefix("--output-file=")
          compile_attempts << [output, File.read("requirements/constraints.txt"), command.include?("--universal")]
          File.write(output, "pydantic-core==2.50.5\n")
        end
      end

      it "stages the nested constraint pin for each output and retains output-specific flags" do
        files = updated_files

        expect(compile_attempts).to contain_exactly(
          ["requirements/core.txt", "pydantic-core==2.50.5\n", false],
          ["requirements/prod-lock.txt", "pydantic-core==2.50.5\n", true]
        )
        expect(files.map(&:name)).to include("requirements/core.txt", "requirements/prod-lock.txt")
        expect(files.find { |file| file.name == "requirements/constraints.txt" }.content)
          .to eq("pydantic-core>=2.50.5,<3.0\n")
      end
    end

    it "updates the requirements.txt" do
      expect(updated_files.count).to eq(1)
      expect(updated_files.first.content).to include("attrs==18.1.0")
      expect(updated_files.first.content)
        .to include("pbr==4.0.2\n    # via mock")
      expect(updated_files.first.content).to include("# This file was autogenerated by uv")
      expect(updated_files.first.content).not_to include("--hash=sha")
    end

    context "with a mismatch in filename" do
      let(:generated_fixture_name) { "uv_pip_compile_unpinned_renamed.txt" }
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test-funky.txt",
          content: fixture("requirements", generated_fixture_name)
        )
      end

      it "updates the requirements.txt" do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content).to include("attrs==18.1.0")
        expect(updated_files.first.content)
          .to include("pbr==4.0.2\n    # via mock")
        expect(updated_files.first.content).to include("# This file was autogenerated by uv")
        expect(updated_files.first.content).not_to include("--hash=sha")
      end
    end

    context "with uv header" do
      let(:manifest_fixture_name) { "unpinned.in" }
      let(:generated_fixture_name) { "uv_pip_compile.txt" }

      it "upgrades attrs to latest" do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content).to include("attrs==18.1.0")
        expect(updated_files.first.content).to include("This file was autogenerated by uv")
        expect(updated_files.first.content).to include("uv pip compile")
      end
    end

    context "with --universal and --python-version flags" do
      let(:manifest_fixture_name) { "universal.in" }
      let(:generated_fixture_name) { "uv_pip_compile_universal.txt" }
      let(:dependency_name) { "urllib3" }
      let(:dependency_version) { "2.2.3" }
      let(:dependency_previous_version) { "2.2.2" }

      it "preserves the --universal and --python-version flags when regenerating" do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content).to include("--universal")
        expect(updated_files.first.content).to include("--python-version 3.8")
      end
    end

    context "with a no-binary flag" do
      let(:manifest_fixture_name) { "no_binary_uv.in" }
      let(:generated_fixture_name) { "uv_pip_compile_no_binary.txt" }
      let(:dependency_name) { "psycopg2" }
      let(:dependency_version) { "2.7.6" }
      let(:dependency_previous_version) { "2.7.4" }

      it "updates the requirements.txt correctly" do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content).to include("psycopg2==2.7.6")
        expect(updated_files.first.content).to include("--no-binary psycopg2")
        expect(updated_files.first.content)
          .not_to include("--no-binary psycopg2==")
      end
    end

    context "with hashes" do
      let(:generated_fixture_name) { "uv_pip_compile_hashes.txt" }

      it "updates the requirements.txt, keeping the hashes" do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content).to include("attrs==18.1.0")
        expect(updated_files.first.content).to include("4b90b09eeeb9b88c35bc64")
        expect(updated_files.first.content).to include("# This file was autogenerated by uv")
      end

      context "when needing an augmented hashin" do
        let(:manifest_fixture_name) { "extra_hashes.in" }
        let(:generated_fixture_name) { "uv_pip_compile_extra_hashes.txt" }
        let(:dependency_name) { "pyasn1-modules" }
        let(:dependency_version) { "0.1.5" }
        let(:dependency_previous_version) { "0.1.4" }

        it "updates the requirements.txt, keeping all the hashes" do
          expect(updated_files.count).to eq(1)
          expect(updated_files.first.content)
            .to include("# This file was autogenerated by uv")
          expect(updated_files.first.content)
            .to include("pyasn1-modules==0.1.5 \\\n    --hash=sha256:01")
          expect(updated_files.first.content)
            .to include("--hash=sha256:b437be576bdf440fc0e930")
          expect(updated_files.first.content)
            .to include("pyasn1==0.3.7 \\\n    --hash=sha256:16")
          expect(updated_files.first.content)
            .to include("--hash=sha256:bb6f5d5507621e0298794b")
          expect(updated_files.first.content)
            .to include("# via pyasn1-modules")
          expect(updated_files.first.content).not_to include("WARNING")
        end
      end

      context "when every index returns nil hashes" do
        let(:manifest_fixture_name) { "extra_hashes.in" }
        let(:generated_fixture_name) { "uv_pip_compile_extra_hashes.txt" }
        let(:dependency_name) { "pyasn1-modules" }
        let(:dependency_version) { "0.1.5" }
        let(:dependency_previous_version) { "0.1.4" }

        before do
          allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess).and_return(nil)
        end

        it "raises DependencyFileNotResolvable instead of returning an empty hash list" do
          expect { updated_files }.to raise_error(Dependabot::DependencyFileNotResolvable)
        end
      end

      context "when an index returns nil hashes but a later index succeeds" do
        let(:manifest_fixture_name) { "extra_hashes.in" }
        let(:generated_fixture_name) { "uv_pip_compile_extra_hashes.txt" }
        let(:dependency_name) { "pyasn1-modules" }
        let(:dependency_version) { "0.1.5" }
        let(:dependency_previous_version) { "0.1.4" }
        let(:updater) do
          described_class.new(
            dependency_files: dependency_files,
            dependencies: [dependency],
            credentials: credentials,
            index_urls: [nil, "http://example.com"]
          )
        end

        before do
          allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
            .and_return(nil, [{ "hash" => "456def" }])
        end

        it "keeps the hashes returned by the working index in the generated file" do
          expect(updated_files.first.content).to include("--hash=sha256:456def")
        end
      end
    end

    context "with another dependency with an unmet marker" do
      let(:manifest_fixture_name) { "unmet_marker.in" }
      let(:generated_fixture_name) { "uv_pip_compile_unmet_marker.txt" }

      it "updates the requirements.txt, keeping the unmet dep out of it" do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content).to include("attrs==18.1.0")
        expect(updated_files.first.content).not_to include("flaky")
      end
    end

    context "with an unsafe dependency" do
      let(:manifest_fixture_name) { "unsafe.in" }
      let(:dependency_name) { "flake8" }
      let(:dependency_version) { "3.6.0" }
      let(:dependency_previous_version) { "3.5.0" }

      context "when not including in the lockfile" do
        let(:generated_fixture_name) { "uv_pip_compile_safe.txt" }

        it "does not include the unsafe dependency" do
          expect(updated_files.count).to eq(1)
          expect(updated_files.first.content).to include("flake8==3.6.0")
          # Distinct from pip-compile, which will not include setuptools as it is considered unsafe dependency
          # UV's default will include it by default. Future major pip-tools version will do the same.
          expect(updated_files.first.content).to include("setuptools")
          expect(updated_files.first.content).to end_with("via flake8\n")
        end
      end

      context "when including in the lockfile" do
        let(:generated_fixture_name) { "uv_pip_compile_unsafe.txt" }

        it "includes the unsafe dependency" do
          expect(updated_files.count).to eq(1)
          expect(updated_files.first.content).to include("flake8==3.6.0")
          expect(updated_files.first.content).to include("setuptools")
        end
      end
    end

    context "with an import of the setup.py" do
      let(:dependency_files) do
        [manifest_file, generated_file, setup_file, pyproject]
      end
      let(:setup_file) do
        Dependabot::DependencyFile.new(
          name: "setup.py",
          content: fixture("setup_files", setup_fixture_name)
        )
      end
      let(:pyproject) do
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: fixture("pyproject_files", "black_configuration.toml")
        )
      end
      let(:manifest_fixture_name) { "imports_setup.in" }
      let(:generated_fixture_name) { "uv_pip_compile_imports_setup.txt" }
      let(:setup_fixture_name) { "small.py" }

      it "updates the requirements.txt", :slow do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content).to include("attrs==18.1.0")
        expect(updated_files.first.content)
          .to include("-e file:///Users/greysteil/code/python-test")
        expect(updated_files.first.content).not_to include("tmp/dependabot")
        expect(updated_files.first.content)
          .to include("pbr==4.0.2\n    # via mock")
        expect(updated_files.first.content).to include("# This file was autogenerated by uv")
        expect(updated_files.first.content).not_to include("--hash=sha")
      end

      context "when needing sanitization", :slow do
        let(:setup_fixture_name) { "small_needs_sanitizing.py" }

        it "updates the requirements.txt" do
          expect(updated_files.count).to eq(1)
          expect(updated_files.first.content).to include("attrs==18.1.0")
        end
      end
    end

    context "with vcs url dependencies" do
      let(:manifest_fixture_name) { "vcs_url.in" }
      let(:generated_fixture_name) { "uv_pip_compile_vcs_url.txt" }

      it "updates the requirements.txt" do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content).to include("attrs==18.1.0")
        expect(updated_files.first.content)
          .to include("mock @ git+https://github.com/testing-cabal/mock.git@286792b2")
      end
    end

    context "with a subdependency" do
      let(:dependency_name) { "pbr" }
      let(:dependency_version) { "4.2.0" }
      let(:dependency_previous_version) { "4.0.2" }
      let(:dependency_requirements) { [] }
      let(:dependency_previous_requirements) { [] }

      it "updates the requirements.txt" do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content)
          .to include("pbr==4.2.0\n    # via mock")
      end
    end

    context "when targeting a non-latest version" do
      let(:dependency_version) { "17.4.0" }

      it "updates the requirements.txt" do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content).to include("attrs==17.4.0")
        expect(updated_files.first.content)
          .to include("pbr==4.0.2\n    # via mock")
        expect(updated_files.first.content).to include("# This file was autogenerated by uv")
        expect(updated_files.first.content).not_to include("--hash=sha")
      end
    end

    context "when the requirement.in file needs to be updated" do
      let(:manifest_fixture_name) { "bounded.in" }
      let(:generated_fixture_name) { "uv_pip_compile_bounded.txt" }

      let(:dependency_requirements) do
        [{
          file: "requirements/test.in",
          requirement: "<=18.1.0",
          groups: [],
          source: nil
        }]
      end
      let(:dependency_previous_requirements) do
        [{
          file: "requirements/test.in",
          requirement: "<=17.4.0",
          groups: [],
          source: nil
        }]
      end

      it "updates the requirements.txt and the requirements.in" do
        expect(updated_files.count).to eq(2)
        expect(updated_files.first.content).to include("Attrs<=18.1.0")
        expect(updated_files.last.content).to include("attrs==18.1.0")
        expect(updated_files.last.content).not_to include("# via mock")
      end

      context "with an additional requirements.txt" do
        let(:dependency_files) { [manifest_file, generated_file, other_txt] }
        let(:other_txt) do
          Dependabot::DependencyFile.new(
            name: "requirements.txt",
            content:
              fixture("requirements", "uv_pip_compile_unpinned.txt")
          )
        end

        let(:dependency_requirements) do
          [{
            file: "requirements/test.in",
            requirement: "<=18.1.0",
            groups: [],
            source: nil
          }, {
            file: "requirements.txt",
            requirement: "==18.1.0",
            groups: [],
            source: nil
          }]
        end
        let(:dependency_previous_requirements) do
          [{
            file: "requirements/test.in",
            requirement: "<=17.4.0",
            groups: [],
            source: nil
          }, {
            file: "requirements.txt",
            requirement: "==17.3.0",
            groups: [],
            source: nil
          }]
        end

        it "updates the other requirements.txt, too" do
          expect(updated_files.count).to eq(3)
          expect(updated_files.first.content).to include("Attrs<=18.1.0")
          expect(updated_files[1].content).to include("attrs==18.1.0")
          expect(updated_files.last.content).to include("attrs==18.1.0")
        end

        context "when it has hashes and only a private index is configured" do
          let(:updater) do
            described_class.new(
              dependency_files: dependency_files,
              dependencies: [dependency],
              credentials: credentials,
              index_urls: ["https://private.example.com/simple"]
            )
          end
          let(:other_txt) do
            Dependabot::DependencyFile.new(
              name: "requirements.txt",
              content: "attrs==17.3.0 --hash=sha256:#{'0' * 64}\n"
            )
          end

          before do
            allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess).and_call_original
            allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
              .with(hash_including(function: "get_dependency_hash"))
              .and_return([{ "hash" => "123abc" }])
          end

          it "looks up the hashes on the private index" do
            expect(updated_files.last.content).to include("attrs==18.1.0 --hash=sha256:123abc")
            expect(Dependabot::SharedHelpers).to have_received(:run_helper_subprocess)
              .with(hash_including(
                      function: "get_dependency_hash",
                      args: %w(attrs 18.1.0 sha256 https://private.example.com/simple)
                    ))
            expect(Dependabot::SharedHelpers).not_to have_received(:run_helper_subprocess)
              .with(hash_including(function: "get_dependency_hash", args: %w(attrs 18.1.0 sha256)))
          end
        end
      end

      context "with multiple requirement.in files" do
        let(:dependency_files) do
          [
            manifest_file, manifest_file2, manifest_file3, manifest_file4,
            generated_file, generated_file2, generated_file3, generated_file4
          ]
        end

        let(:manifest_file2) do
          Dependabot::DependencyFile.new(
            name: "requirements/dev.in",
            content:
              fixture("pip_compile_files", manifest_fixture_name)
          )
        end
        let(:generated_file2) do
          Dependabot::DependencyFile.new(
            name: "requirements/dev.txt",
            content: fixture("requirements", generated_fixture_name)
          )
        end

        let(:manifest_file3) do
          Dependabot::DependencyFile.new(
            name: "requirements/mirror2.in",
            content:
              fixture("pip_compile_files", "imports_mirror.in")
          )
        end
        let(:generated_file3) do
          Dependabot::DependencyFile.new(
            name: "requirements/mirror2.txt",
            content: fixture("requirements", generated_fixture_name)
          )
        end

        let(:manifest_file4) do
          Dependabot::DependencyFile.new(
            name: "requirements/mirror.in",
            content:
              fixture("pip_compile_files", "imports_dev.in")
          )
        end
        let(:generated_file4) do
          Dependabot::DependencyFile.new(
            name: "requirements/mirror.txt",
            content: fixture("requirements", generated_fixture_name)
          )
        end

        let(:dependency_requirements) do
          [{
            file: "requirements/test.in",
            requirement: "<=18.1.0",
            groups: [],
            source: nil
          }, {
            file: "requirements/dev.in",
            requirement: "<=18.1.0",
            groups: [],
            source: nil
          }]
        end
        let(:dependency_previous_requirements) do
          [{
            file: "requirements/test.in",
            requirement: "<=17.4.0",
            groups: [],
            source: nil
          }, {
            file: "requirements/dev.in",
            requirement: "<=17.4.0",
            groups: [],
            source: nil
          }]
        end

        it "updates the other manifest file, too" do
          expect(updated_files.count).to eq(6)
          expect(updated_files[0].name).to eq("requirements/test.in")
          expect(updated_files[1].name).to eq("requirements/dev.in")
          expect(updated_files[2].name).to eq("requirements/test.txt")
          expect(updated_files[3].name).to eq("requirements/dev.txt")
          expect(updated_files[4].name).to eq("requirements/mirror2.txt")
          expect(updated_files[5].name).to eq("requirements/mirror.txt")
          expect(updated_files[0].content).to include("Attrs<=18.1.0")
          expect(updated_files[1].content).to include("Attrs<=18.1.0")
          expect(updated_files[2].content).to include("attrs==18.1.0")
          expect(updated_files[3].content).to include("attrs==18.1.0")
          expect(updated_files[4].content).to include("attrs==18.1.0")
          expect(updated_files[5].content).to include("attrs==18.1.0")
        end
      end
    end

    context "with stripped extras" do
      let(:manifest_fixture_name) { "strip_extras.in" }
      let(:generated_fixture_name) { "uv_pip_compile_strip_extras.txt" }
      let(:dependency_name) { "cachecontrol" }
      let(:dependency_version) { "0.12.10" }
      let(:dependency_previous_version) { "0.12.9" }

      it "doesn't add an extras annotation on cachecontrol" do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content).to include("cachecontrol==0.12.10")
        expect(updated_files.first.content)
          .not_to include("cachecontrol[filecache]==")
      end
    end

    context "with no stripped extras" do
      let(:manifest_fixture_name) { "strip_extras.in" }
      let(:generated_fixture_name) { "uv_pip_compile_no_strip_extras.txt" }
      let(:dependency_name) { "cachecontrol" }
      let(:dependency_version) { "0.12.10" }
      let(:dependency_previous_version) { "0.12.9" }

      it "adds an extras annotation on cachecontrol" do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content).to include("cachecontrol[filecache]==0.12.10")
      end
    end
  end

  describe "#compile_options_fingerprint" do
    subject(:compile_options_fingerprint) { updater.send(:compile_options_fingerprint, options) }

    context "when options contain python-version" do
      let(:options) do
        "--universal --python-version=3.8 --output-file=test.txt"
      end

      it "redacts the python-version value" do
        expect(compile_options_fingerprint)
          .to eq("--universal --python-version=<python_version> --output-file=<output_file>")
      end
    end
  end

  describe "#post_process_compiled_file" do
    subject(:processed_content) do
      updater.send(:post_process_compiled_file, compiled_content, generated_file)
    end

    context "when the compiled file emits a credential-bearing index URL" do
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements.txt",
          content: <<~TXT
            # This file was autogenerated by uv
            --index-url https://pypi.example.com/simple

            attrs==17.3.0
          TXT
        )
      end
      let(:compiled_content) do
        <<~TXT
          # This file was autogenerated by uv
          --index-url https://user:secret-token@pypi.example.com/simple

          attrs==18.1.0
        TXT
      end

      it "strips the credentials from the emitted index URL" do
        expect(processed_content)
          .to include("--index-url https://pypi.example.com/simple")
        expect(processed_content).not_to include("secret-token")
      end
    end

    context "when the compiled file emits a credential-bearing extra index URL" do
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements.txt",
          content: <<~TXT
            # This file was autogenerated by uv
            --extra-index-url https://pypi.example.com/simple

            attrs==17.3.0
          TXT
        )
      end
      let(:compiled_content) do
        <<~TXT
          # This file was autogenerated by uv
          --extra-index-url https://user:secret-token@pypi.example.com/simple

          attrs==18.1.0
        TXT
      end

      it "strips the credentials from the emitted extra index URL" do
        expect(processed_content)
          .to include("--extra-index-url https://pypi.example.com/simple")
        expect(processed_content).not_to include("secret-token")
      end
    end

    context "when the token contains an unescaped @ (no colon)" do
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements.txt",
          content: <<~TXT
            # This file was autogenerated by uv
            --index-url https://pypi.example.com/simple

            attrs==17.3.0
          TXT
        )
      end
      let(:compiled_content) do
        <<~TXT
          # This file was autogenerated by uv
          --index-url https://foo@bar@pypi.example.com/simple

          attrs==18.1.0
        TXT
      end

      it "strips the full userinfo through the last @ before the path" do
        expect(processed_content)
          .to include("--index-url https://pypi.example.com/simple")
        expect(processed_content).not_to include("foo@bar")
        expect(processed_content).not_to include("bar@pypi")
      end
    end

    # `uv export` lists a package once per platform when each platform resolves from its own index, and writes an
    # entry without hashes when its index publishes none (as the PyTorch CUDA indexes do)
    context "when a package is listed once with hashes and once without" do
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements.txt",
          content: <<~TXT
            # This file was autogenerated by uv via the following command:
            #    uv export --frozen --output-file=requirements.txt
            torchvision==0.25.0 ; sys_platform == 'darwin' \\
                --hash=sha256:6c444119c6af8fa48b79c59f1529fc15a45a2bbf823cf85f851e7203d84f727f \\
                --hash=sha256:724f212a58a0d0d758649ce288601056b5f46a01de545702f42bccc5b25cb0cc
            torchvision==0.25.0+cu129 ; sys_platform == 'linux'
          TXT
        )
      end
      let(:compiled_content) { generated_file.content }

      it "keeps the file as it is, without looking up hashes" do
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)

        expect(processed_content).to eq(generated_file.content)
        expect(Dependabot::SharedHelpers).not_to have_received(:run_helper_subprocess)
      end
    end

    # The original entry has hashes, and the recompiled one comes from an index that publishes none
    context "when a package with hashes is recompiled without them" do
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements.txt",
          content: <<~TXT
            # This file was autogenerated by uv via the following command:
            #    uv export --frozen --output-file=requirements.txt
            torchvision==0.25.0 ; sys_platform == 'darwin' \\
                --hash=sha256:6c444119c6af8fa48b79c59f1529fc15a45a2bbf823cf85f851e7203d84f727f \\
                --hash=sha256:724f212a58a0d0d758649ce288601056b5f46a01de545702f42bccc5b25cb0cc
          TXT
        )
      end
      let(:compiled_content) do
        <<~TXT
          # This file was autogenerated by uv via the following command:
          #    uv export --frozen --output-file=requirements.txt
          torchvision==0.25.0+cu129 ; sys_platform == 'linux'
        TXT
      end

      it "keeps the compiled file as it is, without looking up hashes" do
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)

        expect(processed_content).to eq(compiled_content)
        expect(Dependabot::SharedHelpers).not_to have_received(:run_helper_subprocess)
      end
    end

    # Each entry is compared with the entry for the same version, not with the first entry of that name
    context "when a package is listed twice with a different number of hashes" do
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements.txt",
          content: <<~TXT
            # This file was autogenerated by uv via the following command:
            #    uv export --frozen --output-file=requirements.txt
            torch==2.10.0 ; sys_platform == 'darwin' \\
                --hash=sha256:339e05502b6c839db40e88720cb700f5a3b50cda332284873e851772d41b2c1e \\
                --hash=sha256:358bd7125cbec6e692d60618a5eec7f55a51b29e3652a849fd42af021d818023
            torch==2.10.0+cu129 ; sys_platform == 'linux' \\
                --hash=sha256:08dc9eb950efbf2b65a7973e6d00c8c770d697140296841dc3d86cbc8d372a76
          TXT
        )
      end
      let(:compiled_content) { generated_file.content }

      it "keeps the file as it is, without looking up hashes" do
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)

        expect(processed_content).to eq(generated_file.content)
        expect(Dependabot::SharedHelpers).not_to have_received(:run_helper_subprocess)
      end
    end
  end

  describe "#package_hashes_for" do
    let(:name) { "package_name" }
    let(:version) { "1.0.0" }
    let(:algorithm) { "sha256" }

    context "when index_urls is not set" do
      let(:updater) do
        described_class.new(
          dependencies: [],
          dependency_files: [],
          credentials: []
        )
      end

      before do
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess).and_return([{ "hash" => "123abc" }])
      end

      it "returns hash" do
        result = updater.send(:package_hashes_for, name: name, version: version, algorithm: algorithm)
        expect(result).to eq(["--hash=sha256:123abc"])
      end
    end

    context "when multiple index_urls are set" do
      let(:updater) do
        described_class.new(
          dependencies: [],
          dependency_files: [],
          credentials: [],
          index_urls: [nil, "http://example.com"]
        )
      end

      before do
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
          .and_return([{ "hash" => "123abc" }], [{ "hash" => "312cba" }])
      end

      it "returns returns two hashes" do
        result = updater.send(:package_hashes_for, name: name, version: version, algorithm: algorithm)
        expect(result).to eq(%w(--hash=sha256:123abc --hash=sha256:312cba))
      end
    end

    context "when multiple index_urls are set but package does not exist in PyPI" do
      let(:updater) do
        described_class.new(
          dependencies: [],
          dependency_files: [],
          credentials: [],
          index_urls: [nil, "http://example.com"]
        )
      end

      before do
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess).with(
          {
            args: %w(package_name 1.0.0 sha256),
            command: "pyenv exec python3 /opt/python/run.py",
            function: "get_dependency_hash"
          }
        ).and_raise(
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(
            message: "Error message", error_context: {}, error_class: "PackageNotFoundError"
          )
        )

        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
          .with({
            args: %w(package_name 1.0.0 sha256 http://example.com),
            command: "pyenv exec python3 /opt/python/run.py",
            function: "get_dependency_hash"
          }).and_return([{ "hash" => "123abc" }])
      end

      it "returns returns two hashes" do
        result = updater.send(:package_hashes_for, name: name, version: version, algorithm: algorithm)
        expect(result).to eq(["--hash=sha256:123abc"])
      end
    end
  end
end
