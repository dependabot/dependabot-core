# typed: false
# Sorbet cannot resolve the child-context compiled_content fixture. https://srb.help/7003
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/python/file_updater/pip_compile_file_updater"
require "dependabot/shared_helpers"

RSpec.describe Dependabot::Python::FileUpdater::PipCompileFileUpdater do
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
  let(:generated_fixture_name) { "pip_compile_unpinned.txt" }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: dependency_version,
      previous_version: dependency_previous_version,
      requirements: dependency_requirements,
      previous_requirements: dependency_previous_requirements,
      package_manager: "pip"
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

    it "updates the requirements.txt" do
      expect(updated_files.count).to eq(1)
      expect(updated_files.first.content).to include("attrs==18.1.0")
      expect(updated_files.first.content)
        .to include("pbr==4.0.2\n    # via mock")
      expect(updated_files.first.content).to include("# This file is autogen")
      expect(updated_files.first.content).not_to include("--hash=sha")
    end

    context "with a mismatch in filename" do
      let(:generated_fixture_name) { "pip_compile_unpinned_renamed.txt" }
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
        expect(updated_files.first.content).to include("# This file is autogen")
        expect(updated_files.first.content).not_to include("--hash=sha")
      end
    end

    context "with multiple output files from a single input file" do
      let(:dependency_files) { [manifest_file, generated_file, generated_file2] }
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.txt",
          content: fixture("requirements", "pip_compile_multi_output_first.txt")
        )
      end
      let(:generated_file2) do
        Dependabot::DependencyFile.new(
          name: "requirements/test-alt.txt",
          content: fixture("requirements", "pip_compile_multi_output_second.txt")
        )
      end

      it "updates both requirements.txt files" do
        expect(updated_files.count).to eq(2)
        updated_filenames = updated_files.map(&:name)
        expect(updated_filenames).to include("requirements/test.txt")
        expect(updated_filenames).to include("requirements/test-alt.txt")
        updated_files.each do |file|
          expect(file.content).to include("attrs==18.1.0")
          expect(file.content).to include("# This file is autogen")
        end
      end
    end

    context "with a custom header" do
      let(:generated_fixture_name) { "pip_compile_custom_header.txt" }

      it "preserves the header" do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content).to include("attrs==18.1.0")
        expect(updated_files.first.content).to include("make upgrade")
      end
    end

    context "with a no-binary flag" do
      let(:manifest_fixture_name) { "no_binary.in" }
      let(:generated_fixture_name) { "pip_compile_no_binary.txt" }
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
      let(:generated_fixture_name) { "pip_compile_hashes.txt" }

      it "updates the requirements.txt, keeping the hashes" do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content).to include("attrs==18.1.0")
        expect(updated_files.first.content).to include("4b90b09eeeb9b88c35bc64")
        expect(updated_files.first.content)
          .not_to include("# This file is autogen")
      end

      context "when needing an augmented hashin" do
        let(:manifest_fixture_name) { "extra_hashes.in" }
        let(:generated_fixture_name) { "pip_compile_extra_hashes.txt" }
        let(:dependency_name) { "pyasn1-modules" }
        let(:dependency_version) { "0.1.5" }
        let(:dependency_previous_version) { "0.1.4" }

        it "updates the requirements.txt, keeping all the hashes" do
          expect(updated_files.count).to eq(1)
          expect(updated_files.first.content)
            .to include("# This file is autogen")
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
    end

    context "with another dependency with an unmet marker" do
      let(:manifest_fixture_name) { "unmet_marker.in" }
      let(:generated_fixture_name) { "pip_compile_unmet_marker.txt" }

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
        let(:generated_fixture_name) { "pip_compile_safe.txt" }

        it "does not include the unsafe dependency" do
          expect(updated_files.count).to eq(1)
          expect(updated_files.first.content).to include("flake8==3.6.0")
          expect(updated_files.first.content).not_to include("setuptools")
          expect(updated_files.first.content).to end_with("via flake8\n")
        end
      end

      context "when including in the lockfile" do
        let(:generated_fixture_name) { "pip_compile_unsafe.txt" }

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
      let(:generated_fixture_name) { "pip_compile_imports_setup.txt" }
      let(:setup_fixture_name) { "small.py" }

      it "updates the requirements.txt", :slow do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content).to include("attrs==18.1.0")
        expect(updated_files.first.content)
          .to include("-e file:///Users/greysteil/code/python-test")
        expect(updated_files.first.content).not_to include("tmp/dependabot")
        expect(updated_files.first.content)
          .to include("pbr==4.0.2\n    # via mock")
        expect(updated_files.first.content).to include("# This file is autogen")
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

    context "with editable dependencies (that are misordered in the .txt)" do
      let(:manifest_fixture_name) { "editable.in" }
      let(:generated_fixture_name) { "pip_compile_editable.txt" }

      it "updates the requirements.txt" do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content).to include("attrs==18.1.0")
        expect(updated_files.first.content)
          .to include("-e git+https://github.com/testing-cabal/mock.git@2.0.0")
        expect(updated_files.first.content)
          .to include("-e git+https://github.com/box/flaky.git@v3.5.3#egg=flaky")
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

      context "with an uncompiled requirement file, too" do
        let(:dependency_files) do
          [manifest_file, generated_file, requirement_file]
        end
        let(:requirement_file) do
          Dependabot::DependencyFile.new(
            name: "requirements.txt",
            content: fixture("requirements", "pbr.txt")
          )
        end
        let(:dependency_requirements) do
          [{
            file: "requirements.txt",
            requirement: "==4.2.0",
            groups: [],
            source: nil
          }]
        end
        let(:dependency_previous_requirements) do
          [{
            file: "requirements.txt",
            requirement: "==4.0.2",
            groups: [],
            source: nil
          }]
        end

        it "updates the requirements.txt" do
          expect(updated_files.count).to eq(2)
          expect(updated_files.first.content)
            .to include("pbr==4.2.0\n    # via mock")
          expect(updated_files.last.content).to include("pbr==4.2.0")
        end
      end
    end

    context "when targeting a non-latest version" do
      let(:dependency_version) { "17.4.0" }

      it "updates the requirements.txt" do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content).to include("attrs==17.4.0")
        expect(updated_files.first.content)
          .to include("pbr==4.0.2\n    # via mock")
        expect(updated_files.first.content).to include("# This file is autogen")
        expect(updated_files.first.content).not_to include("--hash=sha")
      end
    end

    context "when the requirement.in file needs to be updated" do
      let(:manifest_fixture_name) { "bounded.in" }
      let(:generated_fixture_name) { "pip_compile_bounded.txt" }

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
              fixture("requirements", "pip_compile_unpinned.txt")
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

    context "with incompatible versions" do
      let(:manifest_fixture_name) { "incompatible_versions.in" }
      let(:generated_fixture_name) { "incompatible_versions.txt" }
      let(:dependency_name) { "pyyaml" }
      let(:dependency_version) { "6.0.1" }
      let(:dependency_previous_version) { "5.3.1" }
      let(:dependency_requirements) { [] }
      let(:dependency_previous_requirements) { [] }

      it "raises an error indicating the dependencies are not resolvable", :slow do
        expect { updated_files }.to raise_error(Dependabot::DependencyFileNotResolvable) do |err|
          expect(err.message).to include(
            "There are incompatible versions in the resolved dependencies"
          )
        end
      end
    end

    context "with stripped extras" do
      let(:manifest_fixture_name) { "strip_extras.in" }
      let(:generated_fixture_name) { "pip_compile_strip_extras.txt" }
      let(:dependency_name) { "cachecontrol" }
      let(:dependency_version) { "0.12.10" }
      let(:dependency_previous_version) { "0.12.9" }

      it "doesn't add an extras annotation on cachecontrol" do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content).to include("--strip-extras")
        expect(updated_files.first.content).to include("cachecontrol==0.12.10")
        expect(updated_files.first.content)
          .not_to include("cachecontrol[filecache]==")
      end
    end

    context "with resolver backtracking header" do
      let(:manifest_fixture_name) { "celery_extra_sqs.in" }
      let(:generated_fixture_name) { "pip_compile_resolver_backtracking.txt" }
      let(:dependency_name) { "celery" }
      let(:dependency_version) { "5.2.7" }
      let(:dependency_previous_version) { "5.2.6" }

      it "adds boto3 as dependency" do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content).to include("--resolver=backtracking")
        expect(updated_files.first.content).to include("boto3")
      end
    end

    context "with resolver legacy header" do
      let(:manifest_fixture_name) { "celery_extra_sqs.in" }
      let(:generated_fixture_name) { "pip_compile_resolver_legacy.txt" }
      let(:dependency_name) { "celery" }
      let(:dependency_version) { "5.2.7" }
      let(:dependency_previous_version) { "5.2.6" }

      it "do not include boto3" do
        expect(updated_files.count).to eq(1)
        expect(updated_files.first.content).to include("--resolver=legacy")
        expect(updated_files.first.content).not_to include("boto3")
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
          name: "requirements/test.txt",
          content: <<~TXT
            # This file is autogenerated by pip-compile
            --index-url https://pypi.example.com/simple

            attrs==17.3.0
                # via mock
          TXT
        )
      end
      let(:compiled_content) do
        <<~TXT
          # This file is autogenerated by pip-compile
          --index-url https://user:secret-token@pypi.example.com/simple

          attrs==18.1.0
              # via mock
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
          name: "requirements/test.txt",
          content: <<~TXT
            # This file is autogenerated by pip-compile
            --extra-index-url https://pypi.example.com/simple

            attrs==17.3.0
                # via mock
          TXT
        )
      end
      let(:compiled_content) do
        <<~TXT
          # This file is autogenerated by pip-compile
          --extra-index-url https://user:secret-token@pypi.example.com/simple

          attrs==18.1.0
              # via mock
        TXT
      end

      it "strips the credentials from the emitted extra index URL" do
        expect(processed_content)
          .to include("--extra-index-url https://pypi.example.com/simple")
        expect(processed_content).not_to include("secret-token")
      end
    end

    context "when the compiled file emits an index URL without credentials" do
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.txt",
          content: <<~TXT
            # This file is autogenerated by pip-compile
            --index-url https://pypi.example.com/simple/@odd-path

            attrs==17.3.0
                # via mock
          TXT
        )
      end
      let(:compiled_content) do
        <<~TXT
          # This file is autogenerated by pip-compile
          --index-url https://pypi.example.com/simple/@odd-path

          attrs==18.1.0
              # via mock
        TXT
      end

      it "leaves the URL untouched" do
        expect(processed_content)
          .to include("--index-url https://pypi.example.com/simple/@odd-path")
      end
    end

    context "when the token contains an unescaped @ (no colon)" do
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.txt",
          content: <<~TXT
            # This file is autogenerated by pip-compile
            --index-url https://pypi.example.com/simple

            attrs==17.3.0
                # via mock
          TXT
        )
      end
      let(:compiled_content) do
        <<~TXT
          # This file is autogenerated by pip-compile
          --index-url https://foo@bar@pypi.example.com/simple

          attrs==18.1.0
              # via mock
        TXT
      end

      it "strips the full userinfo through the last @ before the path" do
        expect(processed_content)
          .to include("--index-url https://pypi.example.com/simple")
        expect(processed_content).not_to include("foo@bar")
        expect(processed_content).not_to include("bar@pypi")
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

    context "when index_url is a relative path" do
      let(:updater) do
        described_class.new(
          dependencies: [],
          dependency_files: [],
          credentials: [],
          index_urls: ["/pypi"]
        )
      end

      before do
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess).with(
          {
            args: %w(package_name 1.0.0 sha256 https://pypi.org),
            command: "pyenv exec python3 /opt/python/run.py",
            function: "get_dependency_hash"
          }
        ).and_return([{ "hash" => "abc123" }])
      end

      it "replaces relative index_url with https://pypi.org and returns hash" do
        result = updater.send(:package_hashes_for, name: "package_name", version: "1.0.0", algorithm: "sha256")
        expect(result).to eq(["--hash=sha256:abc123"])
      end
    end
  end

  describe "#updated_dependency_files command options" do
    let(:language_version_manager) do
      instance_double(
        Dependabot::Python::LanguageVersionManager,
        install_required_python: nil,
        python_major_minor: "3.10"
      )
    end
    let(:abort_error) do
      Dependabot::SharedHelpers::HelperSubprocessFailed.new(
        message: "stop after command assertion",
        error_context: {},
        error_class: "CommandAssertion"
      )
    end

    before do
      allow(updater).to receive(:language_version_manager).and_return(language_version_manager)
    end

    context "when the job runs in the requirements directory" do
      let(:manifest_file) do
        Dependabot::DependencyFile.new(name: "test.in", directory: "/requirements", content: "attrs\n")
      end
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "test.txt",
          directory: "/requirements",
          content: <<~TXT
            #
            # This file is autogenerated by pip-compile
            #
            attrs==17.3.0
                # via -r requirements/test.in
          TXT
        )
      end
      let(:dependency_requirements) do
        [{ file: "test.in", requirement: nil, groups: [], source: nil }]
      end
      let(:dependency_previous_requirements) { dependency_requirements }

      before do
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |cmd, **_kwargs|
          next "" unless cmd.start_with?("pyenv exec pip-compile")

          File.write("test.txt", <<~TXT)
            #
            # This file is autogenerated by pip-compile
            #
            attrs==18.1.0
                # via -r test.in
          TXT
          ""
        end
      end

      it "keeps the full -r path in the returned file" do
        content = updater.updated_dependency_files.find { |f| f.name == "test.txt" }.content
        expect(content).to include("attrs==18.1.0\n    # via -r requirements/test.in")
      end
    end

    context "when an index returns nil hashes but a later index succeeds" do
      let(:updater) do
        described_class.new(
          dependency_files: dependency_files,
          dependencies: [dependency],
          credentials: credentials,
          index_urls: [nil, "http://example.com"]
        )
      end
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.txt",
          content: <<~TXT
            #
            # This file is autogenerated by pip-compile
            #
            attrs==17.3.0 \\
                --hash=sha256:1c7960ccfd6a005cd9f7ba884e6316b5e430a3f1a6c37c5f87d8b43f83b54ec9 \\
                --hash=sha256:a17a9573a6f475c99b551c0e0a812707ddda1ec9653bed04c13841404ed6f450
          TXT
        )
      end
      let(:compiled_content) do
        <<~TXT
          #
          # This file is autogenerated by pip-compile
          #
          attrs==18.1.0 \\
              --hash=sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc
        TXT
      end

      before do
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |cmd, **_kwargs|
          next "" unless cmd.start_with?("pyenv exec pip-compile")

          File.write("requirements/test.txt", compiled_content)
          ""
        end

        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
          .and_return(nil, [{ "hash" => "456def" }])
      end

      it "keeps the hashes returned by the working index in the generated file" do
        expect(updater.updated_dependency_files.first.content).to include("--hash=sha256:456def")
      end
    end

    context "when every index returns nil hashes" do
      let(:updater) do
        described_class.new(
          dependency_files: dependency_files,
          dependencies: [dependency],
          credentials: credentials,
          index_urls: [nil, "http://example.com"]
        )
      end
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.txt",
          content: <<~TXT
            #
            # This file is autogenerated by pip-compile
            #
            attrs==17.3.0 \\
                --hash=sha256:1c7960ccfd6a005cd9f7ba884e6316b5e430a3f1a6c37c5f87d8b43f83b54ec9 \\
                --hash=sha256:a17a9573a6f475c99b551c0e0a812707ddda1ec9653bed04c13841404ed6f450
          TXT
        )
      end
      let(:compiled_content) do
        <<~TXT
          #
          # This file is autogenerated by pip-compile
          #
          attrs==18.1.0 \\
              --hash=sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc
        TXT
      end

      before do
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |cmd, **_kwargs|
          next "" unless cmd.start_with?("pyenv exec pip-compile")

          File.write("requirements/test.txt", compiled_content)
          ""
        end

        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess).and_return(nil)
      end

      it "raises DependencyFileNotResolvable instead of returning an empty hash list" do
        expect { updater.updated_dependency_files }
          .to raise_error(Dependabot::DependencyFileNotResolvable)
      end
    end

    context "when lockfile header includes --unsafe-package" do
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.txt",
          content: <<~TXT
            #
            # This file is autogenerated by pip-compile
            # To update, run:
            #
            #    pip-compile --output-file=requirements/test.txt --unsafe-package=aiohttp requirements/test.in
            #
            attrs==17.3.0
          TXT
        )
      end

      it "passes --unsafe-package to pip-compile" do
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |cmd, **_kwargs|
          next "" unless cmd.start_with?("pyenv exec pip-compile")

          expect(cmd).to match(/--unsafe-package\\?=aiohttp/)
          raise abort_error
        end

        expect { updater.updated_dependency_files }
          .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, "stop after command assertion")
      end
    end

    context "when .pip-tools.toml includes unsafe-package" do
      let(:dependency_files) { [manifest_file, generated_file, pip_tools_config] }
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.txt",
          content: <<~TXT
            #
            # This file is autogenerated by pip-compile
            # To update, run:
            #
            #    pip-compile --output-file=requirements/test.txt requirements/test.in
            #
            attrs==17.3.0
          TXT
        )
      end
      let(:pip_tools_config) do
        Dependabot::DependencyFile.new(
          name: ".pip-tools.toml",
          content: <<~TOML
            [pip-tools]
            resolver = "backtracking"
            strip-extras = true
            unsafe-package = ["aiohttp"]
          TOML
        )
      end

      it "passes options derived from .pip-tools.toml to pip-compile" do
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |cmd, **_kwargs|
          next "" unless cmd.start_with?("pyenv exec pip-compile")

          expect(cmd).to include("--strip-extras")
          expect(cmd).to match(/--resolver\\?=backtracking/)
          expect(cmd).to match(/--unsafe-package\\?=aiohttp/)
          raise abort_error
        end

        expect { updater.updated_dependency_files }
          .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, "stop after command assertion")
      end
    end
  end

  describe "#post_process_compiled_file" do
    context "when via annotations have shortened -r paths for subdirectory files" do
      let(:manifest_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.in",
          content: "attrs\nflaky\n"
        )
      end
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.txt",
          content: original_compiled_content
        )
      end

      let(:original_compiled_content) do
        <<~TXT
          #
          # This file is autogenerated by pip-compile
          #
          #    pip-compile --output-file=requirements/test.txt requirements/test.in
          #
          attrs==17.3.0
              # via -r requirements/test.in
          flaky==3.4.0
              # via -r requirements/test.in
          six==1.11.0
              # via
              #   -r requirements/test.in
              #   attrs
        TXT
      end

      let(:updated_compiled_content) do
        <<~TXT
          #
          # This file is autogenerated by pip-compile
          #
          #    pip-compile --output-file=requirements/test.txt requirements/test.in
          #
          attrs==18.1.0
              # via -r test.in
          flaky==3.4.0
              # via -r test.in
          six==1.11.0
              # via
              #   -r test.in
              #   attrs
        TXT
      end

      it "restores the full path in via annotations" do
        result = updater.send(:post_process_compiled_file, updated_compiled_content, generated_file)
        expect(result).to include("# via -r requirements/test.in")
        expect(result).not_to include("# via -r test.in")
        expect(result).to include("#   -r requirements/test.in")
        expect(result).not_to include("#   -r test.in")
      end
    end

    context "when the original via annotations reference -r files sharing a basename" do
      let(:manifest_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.in",
          content: "attrs\n"
        )
      end
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.txt",
          content: original_compiled_content
        )
      end

      let(:original_compiled_content) do
        <<~TXT
          #
          # This file is autogenerated by pip-compile
          #
          attrs==17.3.0
              # via
              #   -r requirements/dev/test.in
              #   -r requirements/prod/test.in
        TXT
      end

      let(:updated_compiled_content) do
        <<~TXT
          #
          # This file is autogenerated by pip-compile
          #
          attrs==18.1.0
              # via -r test.in
        TXT
      end

      it "leaves the ambiguous path unchanged" do
        result = updater.send(:post_process_compiled_file, updated_compiled_content, generated_file)
        expect(result).to include("# via -r test.in")
      end
    end

    context "when the full paths sharing a basename are already present" do
      let(:manifest_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.in",
          content: "attrs\n"
        )
      end
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.txt",
          content: original_compiled_content
        )
      end

      let(:original_compiled_content) do
        <<~TXT
          attrs==17.3.0
              # via
              #   -r requirements/dev/test.in
              #   -r requirements/prod/test.in
        TXT
      end

      let(:updated_compiled_content) do
        <<~TXT
          attrs==18.1.0
              # via
              #   -r requirements/dev/test.in
              #   -r requirements/prod/test.in
        TXT
      end

      it "leaves both paths unchanged" do
        result = updater.send(:post_process_compiled_file, updated_compiled_content, generated_file)
        expect(result).to include("#   -r requirements/dev/test.in")
        expect(result).to include("#   -r requirements/prod/test.in")
      end
    end

    context "when via annotations are inline" do
      let(:manifest_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.in",
          content: "attrs\n"
        )
      end
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.txt",
          content: original_compiled_content
        )
      end

      let(:original_compiled_content) do
        <<~TXT
          attrs==17.3.0             # via -r requirements/test.in
          six==1.11.0               # via attrs, -r requirements/test.in
        TXT
      end

      let(:updated_compiled_content) do
        <<~TXT
          attrs==18.1.0             # via -r test.in
          six==1.11.0               # via attrs, -r test.in
        TXT
      end

      it "restores the full path in inline annotations" do
        result = updater.send(:post_process_compiled_file, updated_compiled_content, generated_file)
        expect(result).to include("attrs==18.1.0             # via -r requirements/test.in")
        expect(result).to include("six==1.11.0               # via attrs, -r requirements/test.in")
      end
    end

    context "when one shortened path is a prefix of another" do
      let(:manifest_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.in",
          content: "attrs\n"
        )
      end
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.txt",
          content: original_compiled_content
        )
      end

      let(:original_compiled_content) do
        <<~TXT
          attrs==17.3.0
              # via
              #   -r requirements/test.in
              #   -r other/test.in.txt
        TXT
      end

      let(:updated_compiled_content) do
        <<~TXT
          attrs==18.1.0
              # via
              #   -r test.in
              #   -r test.in.txt
        TXT
      end

      it "restores each path in full" do
        result = updater.send(:post_process_compiled_file, updated_compiled_content, generated_file)
        expect(result).to include("#   -r other/test.in.txt")
        expect(result).to include("#   -r requirements/test.in")
      end
    end

    context "when via annotations have correct paths (root-level files)" do
      let(:manifest_file) do
        Dependabot::DependencyFile.new(
          name: "test.in",
          content: "attrs\n"
        )
      end
      let(:generated_file) do
        Dependabot::DependencyFile.new(
          name: "test.txt",
          content: original_root_content
        )
      end

      let(:original_root_content) do
        <<~TXT
          #
          # This file is autogenerated by pip-compile
          #
          attrs==17.3.0
              # via -r test.in
        TXT
      end

      let(:updated_root_content) do
        <<~TXT
          #
          # This file is autogenerated by pip-compile
          #
          attrs==18.1.0
              # via -r test.in
        TXT
      end

      it "leaves the paths unchanged" do
        result = updater.send(:post_process_compiled_file, updated_root_content, generated_file)
        expect(result).to include("# via -r test.in")
      end
    end
  end
end
