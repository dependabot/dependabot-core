# typed: false
# frozen_string_literal: true

# Sorbet cannot resolve filenames and project_name fixtures defined only in child contexts.

require "spec_helper"
require "dependabot/bazel/file_fetcher"
require_common_spec "file_fetchers/shared_examples_for_file_fetchers"

RSpec.describe Dependabot::Bazel::FileFetcher do
  let(:credentials) do
    [{
      "type" => "git_source",
      "host" => "github.com",
      "username" => "x-access-token",
      "password" => "token"
    }]
  end
  let(:url) { github_url + "repos/example/repo/contents/" }
  let(:github_url) { "https://api.github.com/" }
  let(:directory) { "/" }
  let(:source) do
    Dependabot::Source.new(
      provider: "github",
      repo: "example/repo",
      directory: directory
    )
  end
  let(:file_fetcher_instance) do
    described_class.new(
      source: source,
      credentials: credentials,
      repo_contents_path: nil
    )
  end

  before do
    allow(file_fetcher_instance).to receive_messages(commit: "sha", allow_beta_ecosystems?: true)
  end

  it_behaves_like "a dependency file fetcher"

  describe ".required_files_in?" do
    subject { described_class.required_files_in?(filenames) }

    context "with a WORKSPACE file" do
      let(:filenames) { %w(WORKSPACE README.md) }

      it { is_expected.to be(true) }
    end

    context "with a WORKSPACE.bazel file" do
      let(:filenames) { %w(WORKSPACE.bazel README.md) }

      it { is_expected.to be(true) }
    end

    context "with a MODULE.bazel file" do
      let(:filenames) { %w(MODULE.bazel README.md) }

      it { is_expected.to be(true) }
    end

    context "with a *.MODULE.bazel file" do
      let(:filenames) { %w(deps.MODULE.bazel README.md) }

      it { is_expected.to be(true) }
    end

    context "without any Bazel files" do
      let(:filenames) { %w(README.md package.json) }

      it { is_expected.to be(false) }
    end
  end

  describe "#fetch_files" do
    subject(:fetched_files) { file_fetcher_instance.fetch_files }

    before do
      allow(file_fetcher_instance).to receive(:allow_beta_ecosystems?).and_return(true)
    end

    context "with a WORKSPACE file" do
      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_simple.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + "WORKSPACE?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_workspace.json"),
            headers: { "content-type" => "application/json" }
          )
        # BUILD file is listed in contents_bazel_simple.json, so we need to stub its content
        stub_request(:get, url + "BUILD?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_build.json"),
            headers: { "content-type" => "application/json" }
          )

        # Stub optional config files that may be fetched
        stub_request(:get, url + ".bazelrc?ref=sha").to_return(status: 404)
        stub_request(:get, url + "MODULE.bazel.lock?ref=sha").to_return(status: 404)
        stub_request(:get, url + ".bazelversion?ref=sha").to_return(status: 404)
        stub_request(:get, url + "maven_install.json?ref=sha").to_return(status: 404)
        stub_request(:get, url + "BUILD.bazel?ref=sha").to_return(status: 404)
      end

      it "fetches the WORKSPACE file" do
        expect(fetched_files.map(&:name)).to contain_exactly("WORKSPACE", "BUILD")
      end
    end

    context "with a MODULE.bazel file" do
      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + "MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module_file.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      it "fetches the MODULE.bazel file" do
        expect(fetched_files.map(&:name)).to include("MODULE.bazel")
      end

      context "with a maven_install.json file" do
        before do
          stub_request(:get, url + "?ref=sha")
            .to_return(
              status: 200,
              body: fixture("github", "contents_bazel_with_maven_install.json"),
              headers: { "content-type" => "application/json" }
            )

          stub_request(:get, url + "maven_install.json?ref=sha")
            .to_return(
              status: 200,
              body: fixture("github", "contents_bazel_maven_install.json"),
              headers: { "content-type" => "application/json" }
            )
        end

        it "includes maven_install.json" do
          expect(fetched_files.map(&:name)).to include("maven_install.json")
        end
      end
    end

    context "with MODULE.bazel and *.MODULE.bazel files" do
      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_with_additional_module.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + "MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module_file.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + "deps.MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_deps_module_file.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      it "fetches all MODULE.bazel files including *.MODULE.bazel files" do
        expect(fetched_files.map(&:name)).to include("MODULE.bazel", "deps.MODULE.bazel")
      end
    end

    context "without any required files" do
      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_empty.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      it "raises a DependencyFileNotFound error" do
        expect { fetched_files }.to raise_error(
          Dependabot::DependencyFileNotFound,
          /must contain a WORKSPACE, WORKSPACE.bazel, or MODULE.bazel file/
        )
      end
    end
  end

  describe "fetching .bazelversion from parent directories" do
    subject(:fetched_files) { file_fetcher_instance.fetch_files }

    context "when working in a subdirectory and .bazelversion is in parent" do
      let(:directory) { "/services" }

      before do
        # Subdirectory contents (no .bazelversion)
        stub_request(:get, url + "services?ref=sha")
          .to_return(
            status: 200,
            body: JSON.generate(
              [
                {
                  "name" => "MODULE.bazel",
                  "path" => "services/MODULE.bazel",
                  "type" => "file",
                  "sha" => "abc123"
                }
              ]
            ),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "services/MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module_file.json"),
            headers: { "content-type" => "application/json" }
          )

        # No .bazelversion in subdirectory
        stub_request(:get, url + "services/.bazelversion?ref=sha")
          .to_return(status: 404)

        # Parent directory contents listing (needed for file_fetcher to check parent)
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: JSON.generate(
              [
                {
                  "name" => ".bazelversion",
                  "path" => ".bazelversion",
                  "type" => "file"
                },
                {
                  "name" => "services",
                  "path" => "services",
                  "type" => "dir"
                }
              ]
            ),
            headers: { "content-type" => "application/json" }
          )

        # .bazelversion exists in parent directory
        stub_request(:get, url + ".bazelversion?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_version.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      it "fetches .bazelversion from parent directory" do
        expect(fetched_files.map(&:name)).to include(".bazelversion")
        bazelversion_file = fetched_files.find { |f| f.name == ".bazelversion" }
        expect(bazelversion_file).not_to be_nil
        expect(bazelversion_file.content).to eq("6.0.0\n")
      end

      it "includes MODULE.bazel from subdirectory" do
        expect(fetched_files.map(&:name)).to include("MODULE.bazel")
      end
    end

    context "when .bazelversion exists in current subdirectory" do
      let(:directory) { "/workspace" }

      before do
        stub_request(:get, url + "workspace?ref=sha")
          .to_return(
            status: 200,
            body: JSON.generate(
              [
                {
                  "name" => "MODULE.bazel",
                  "path" => "workspace/MODULE.bazel",
                  "type" => "file",
                  "sha" => "abc123"
                },
                {
                  "name" => ".bazelversion",
                  "path" => "workspace/.bazelversion",
                  "type" => "file",
                  "sha" => "def456"
                }
              ]
            ),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "workspace/MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module_file.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "workspace/.bazelversion?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_version_7.json"),
            headers: { "content-type" => "application/json" }
          )

        # Root directory also has .bazelversion but should be ignored
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: JSON.generate(
              [
                {
                  "name" => ".bazelversion",
                  "path" => ".bazelversion",
                  "type" => "file"
                },
                {
                  "name" => "workspace",
                  "path" => "workspace",
                  "type" => "dir"
                }
              ]
            ),
            headers: { "content-type" => "application/json" }
          )
      end

      it "uses .bazelversion from current directory (not parent)" do
        expect(fetched_files.map(&:name)).to include(".bazelversion")
        bazelversion_file = fetched_files.find { |f| f.name == ".bazelversion" }
        expect(bazelversion_file.content).to eq("7.0.0\n")
      end
    end

    context "when .bazelversion does not exist anywhere" do
      let(:directory) { "/apps" }

      before do
        stub_request(:get, url + "apps?ref=sha")
          .to_return(
            status: 200,
            body: JSON.generate(
              [
                {
                  "name" => "MODULE.bazel",
                  "path" => "apps/MODULE.bazel",
                  "type" => "file",
                  "sha" => "abc123"
                }
              ]
            ),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "apps/MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module_file.json"),
            headers: { "content-type" => "application/json" }
          )

        # Parent directory contents listing (no .bazelversion)
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: JSON.generate(
              [
                {
                  "name" => "apps",
                  "path" => "apps",
                  "type" => "dir"
                }
              ]
            ),
            headers: { "content-type" => "application/json" }
          )

        # No .bazelversion anywhere
        stub_request(:get, url + "apps/.bazelversion?ref=sha")
          .to_return(status: 404)
        stub_request(:get, url + ".bazelversion?ref=sha")
          .to_return(status: 404)
      end

      it "does not include .bazelversion in fetched files" do
        expect(fetched_files.map(&:name)).not_to include(".bazelversion")
      end

      it "still fetches MODULE.bazel successfully" do
        expect(fetched_files.map(&:name)).to include("MODULE.bazel")
      end
    end
  end

  describe "#ecosystem_versions" do
    subject(:ecosystem_versions) { file_fetcher_instance.ecosystem_versions }

    context "with a .bazelversion file" do
      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_with_version.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + ".bazelversion?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_version.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      it "returns the Bazel version from .bazelversion" do
        expect(ecosystem_versions).to eq({ package_managers: { "bazel" => "6.0.0" } })
      end
    end

    context "with a multi-line .bazelversion file (BuildBuddy wrapper)" do
      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_with_version.json"),
            headers: { "content-type" => "application/json" }
          )
        allow(file_fetcher_instance).to receive(:fetch_file_if_present).with(".bazelversion").and_return(
          Dependabot::DependencyFile.new(
            name: ".bazelversion",
            content: "buildbuddy-io/5.0.321\n9.1.0\n"
          )
        )
      end

      it "extracts the Bazel version from the multi-line wrapper file" do
        expect(ecosystem_versions).to eq({ package_managers: { "bazel" => "9.1.0" } })
      end
    end

    context "without a .bazelversion file" do
      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_simple.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + ".bazelversion?ref=sha")
          .to_return(status: 404)
      end

      it "returns unknown version" do
        expect(ecosystem_versions).to eq({ package_managers: { "bazel" => "unknown" } })
      end
    end
  end

  describe "#referenced_files_from_modules" do
    subject(:fetched_files) { file_fetcher_instance.fetch_files }

    context "with MODULE.bazel containing lock_file and requirements_lock references" do
      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_with_references.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module_with_references.json"),
            headers: { "content-type" => "application/json" }
          )

        # Mock referenced files
        stub_request(:get, url + "maven_install.json?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_maven_install.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "python/requirements.txt?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_python_requirements.json"),
            headers: { "content-type" => "application/json" }
          )

        # Stub directory listings (needed for fetch_file_if_present to check if files exist)
        stub_request(:get, url + "python?ref=sha")
          .to_return(
            status: 200,
            body: '[{"name": "requirements.txt", "type": "file"}, {"name": "BUILD.bazel", "type": "file"}]',
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "tools/jol?ref=sha")
          .to_return(
            status: 200,
            body: '[{"name": "jol_maven_install.json", "type": "file"}, {"name": "BUILD.bazel", "type": "file"}]',
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "tools/benchmarks?ref=sha")
          .to_return(
            status: 200,
            body: '[{"name": "jmh_maven_install.json", "type": "file"}]',
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "tools/jol/jol_maven_install.json?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_jol_maven_install.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "tools/benchmarks/jmh_maven_install.json?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_maven_install.json"),
            headers: { "content-type" => "application/json" }
          )

        # Mock BUILD files for directories
        stub_request(:get, url + "BUILD?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + "BUILD.bazel?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + "python/BUILD?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + "python/BUILD.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_python_build.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "tools/jol/BUILD?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + "tools/jol/BUILD.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_tools_jol_build.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "tools/benchmarks/BUILD?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + "tools/benchmarks/BUILD.bazel?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + ".bazelversion?ref=sha")
          .to_return(status: 404)

        # Stub optional config files
        stub_request(:get, url + ".bazelrc?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + "MODULE.bazel.lock?ref=sha")
          .to_return(status: 404)
      end

      it "fetches lock files referenced in lock_file attributes" do
        expect(fetched_files.map(&:name)).to include(
          "maven_install.json",
          "tools/jol/jol_maven_install.json",
          "tools/benchmarks/jmh_maven_install.json"
        )
      end

      it "fetches requirements files referenced in requirements_lock attributes" do
        expect(fetched_files.map(&:name)).to include("python/requirements.txt")
      end

      it "fetches BUILD.bazel files from directories containing referenced files" do
        expect(fetched_files.map(&:name)).to include(
          "python/BUILD.bazel",
          "tools/jol/BUILD.bazel"
        )
      end

      it "does not fail when BUILD files are missing from some directories" do
        expect(fetched_files.map(&:name)).not_to include("tools/benchmarks/BUILD.bazel")
        expect(fetched_files.map(&:name)).to include("tools/benchmarks/jmh_maven_install.json")
      end

      it "handles @repo//path:file format correctly" do
        maven_file = fetched_files.find { |f| f.name == "maven_install.json" }
        expect(maven_file).not_to be_nil
      end

      it "handles //path:file format correctly" do
        python_file = fetched_files.find { |f| f.name == "python/requirements.txt" }
        expect(python_file).not_to be_nil
      end

      it "fetches all files needed for bazel mod tidy to succeed" do
        expected_files = [
          "MODULE.bazel",
          "maven_install.json",
          "python/requirements.txt",
          "python/BUILD.bazel",
          "tools/jol/jol_maven_install.json",
          "tools/jol/BUILD.bazel",
          "tools/benchmarks/jmh_maven_install.json"
        ]
        expect(fetched_files.map(&:name)).to include(*expected_files)
      end
    end

    context "with MODULE.bazel containing from_file references and missing lock files" do
      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_with_from_file.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module_with_from_file.json"),
            headers: { "content-type" => "application/json" }
          )

        # Mock go.mod file (referenced via from_file)
        stub_request(:get, url + "go.mod?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_go_mod.json"),
            headers: { "content-type" => "application/json" }
          )

        # Mock lock file that exists
        stub_request(:get, url + "containers/distroless/base.lock.json?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_distroless_lock.json"),
            headers: { "content-type" => "application/json" }
          )

        # Mock lock file that doesn't exist yet (will be generated by Bazel)
        stub_request(:get, url + "containers/distroless/util-container.lock.json?ref=sha")
          .to_return(status: 404)

        # Mock directory listings
        stub_request(:get, url + "containers/distroless?ref=sha")
          .to_return(
            status: 200,
            body: '[{"name": "base.lock.json", "type": "file"}, {"name": "BUILD", "type": "file"}]',
            headers: { "content-type" => "application/json" }
          )

        # Mock BUILD files
        stub_request(:get, url + "BUILD?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + "BUILD.bazel?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + "containers/distroless/BUILD?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_distroless_build.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "containers/distroless/BUILD.bazel?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + ".bazelversion?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + ".bazelrc?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + "MODULE.bazel.lock?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + "maven_install.json?ref=sha")
          .to_return(status: 404)
      end

      it "fetches files referenced in from_file attributes" do
        expect(fetched_files.map(&:name)).to include("go.mod")
      end

      it "fetches BUILD files for directories even when referenced file doesn't exist" do
        # containers/distroless/util-container.lock.json doesn't exist, but we still need the BUILD file
        expect(fetched_files.map(&:name)).to include("containers/distroless/BUILD")
      end

      it "fetches files that exist" do
        expect(fetched_files.map(&:name)).to include("containers/distroless/base.lock.json")
      end

      it "doesn't fail when referenced lock file doesn't exist" do
        # util-container.lock.json doesn't exist yet (will be generated by Bazel)
        expect(fetched_files.map(&:name)).not_to include("containers/distroless/util-container.lock.json")
      end
    end

    context "without a checkout and with module extension file references" do
      let(:module_content) { 'crate.from_cargo(manifests = ["//rust:Cargo.toml"])' }

      before do
        files = {
          "MODULE.bazel" => module_content,
          "rust/Cargo.toml" => "[package]\nname = \"example\"\n",
          "rust/BUILD.bazel" => 'exports_files(["Cargo.toml"])'
        }

        ["", "rust"].each do |dir|
          entries = files.keys.select { |path| File.dirname(path) == (dir.empty? ? "." : dir) }
          contents = entries.map { |path| { name: File.basename(path), path: path, type: "file" } }
          stub_request(:get, url + "#{dir}?ref=sha")
            .to_return(status: 200, body: contents.to_json, headers: { "content-type" => "application/json" })
        end

        files.each do |path, content|
          body = { name: File.basename(path), path: path, type: "file",
                   content: Base64.strict_encode64(content), encoding: "base64" }
          stub_request(:get, url + "#{path}?ref=sha")
            .to_return(status: 200, body: body.to_json, headers: { "content-type" => "application/json" })
        end
      end

      it "fetches the referenced file and its package BUILD file" do
        expect(fetched_files.map(&:name)).to include("rust/Cargo.toml", "rust/BUILD.bazel")
      end

      context "with a triple-quoted file label" do
        let(:module_content) { 'crate.from_cargo(manifests = ["""//rust:Cargo.toml"""])' }

        it "still resolves file labels that are not safe for dependency rewriting" do
          expect(fetched_files.map(&:name)).to include("rust/Cargo.toml", "rust/BUILD.bazel")
        end
      end
    end

    context "when MODULE.bazel has no file references" do
      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module_file.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + ".bazelversion?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + "BUILD?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + "BUILD.bazel?ref=sha")
          .to_return(status: 404)

        # Stub optional config files
        stub_request(:get, url + ".bazelrc?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + "MODULE.bazel.lock?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + "maven_install.json?ref=sha")
          .to_return(status: 404)
      end

      it "does not attempt to fetch referenced files" do
        expect(fetched_files.map(&:name)).to eq(["MODULE.bazel"])
      end
    end
  end

  describe "fetching local_path_override directories" do
    subject(:fetched_files) { file_fetcher_instance.fetch_files }

    context "with MODULE.bazel containing local_path_override" do
      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_with_local_override.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module_with_local_override.json"),
            headers: { "content-type" => "application/json" }
          )

        # Mock the local_path_override directory listing
        stub_request(:get, url + "third_party/remoteapis?ref=sha")
          .to_return(
            status: 200,
            body: '[{"name": "MODULE.bazel", "path": "third_party/remoteapis/MODULE.bazel", "type": "file"}, ' \
                  '{"name": "BUILD.bazel", "path": "third_party/remoteapis/BUILD.bazel", "type": "file"}]',
            headers: { "content-type" => "application/json" }
          )

        # Mock the local_path_override directory files
        stub_request(:get, url + "third_party/remoteapis/MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_remoteapis_module.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "third_party/remoteapis/BUILD?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + "third_party/remoteapis/BUILD.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_remoteapis_build.json"),
            headers: { "content-type" => "application/json" }
          )

        # Stub other optional config files
        stub_request(:get, url + ".bazelrc?ref=sha").to_return(status: 404)
        stub_request(:get, url + "MODULE.bazel.lock?ref=sha").to_return(status: 404)
        stub_request(:get, url + ".bazelversion?ref=sha").to_return(status: 404)
        stub_request(:get, url + "maven_install.json?ref=sha").to_return(status: 404)
        stub_request(:get, url + "BUILD?ref=sha").to_return(status: 404)
        stub_request(:get, url + "BUILD.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_root_build.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      it "fetches MODULE.bazel from the local_path_override directory" do
        expect(fetched_files.map(&:name)).to include("third_party/remoteapis/MODULE.bazel")
      end

      it "fetches BUILD.bazel from the local_path_override directory" do
        expect(fetched_files.map(&:name)).to include("third_party/remoteapis/BUILD.bazel")
      end

      it "includes the main MODULE.bazel file" do
        expect(fetched_files.map(&:name)).to include("MODULE.bazel")
      end
    end

    context "when local_path_override directory uses WORKSPACE instead of MODULE.bazel" do
      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_with_local_override.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module_with_local_override.json"),
            headers: { "content-type" => "application/json" }
          )

        # Mock the local_path_override directory listing
        stub_request(:get, url + "third_party/remoteapis?ref=sha")
          .to_return(
            status: 200,
            body: '[{"name": "WORKSPACE", "path": "third_party/remoteapis/WORKSPACE", "type": "file"}, ' \
                  '{"name": "BUILD", "path": "third_party/remoteapis/BUILD", "type": "file"}]',
            headers: { "content-type" => "application/json" }
          )

        # This local override directory has WORKSPACE instead of MODULE.bazel
        stub_request(:get, url + "third_party/remoteapis/MODULE.bazel?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + "third_party/remoteapis/WORKSPACE.bazel?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + "third_party/remoteapis/WORKSPACE?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_remoteapis_workspace.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "third_party/remoteapis/BUILD?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_remoteapis_build.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "third_party/remoteapis/BUILD.bazel?ref=sha")
          .to_return(status: 404)

        # Stub other optional config files
        stub_request(:get, url + ".bazelrc?ref=sha").to_return(status: 404)
        stub_request(:get, url + "MODULE.bazel.lock?ref=sha").to_return(status: 404)
        stub_request(:get, url + ".bazelversion?ref=sha").to_return(status: 404)
        stub_request(:get, url + "maven_install.json?ref=sha").to_return(status: 404)
        stub_request(:get, url + "BUILD?ref=sha").to_return(status: 404)
        stub_request(:get, url + "BUILD.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_root_build.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      it "fetches WORKSPACE from the local_path_override directory" do
        expect(fetched_files.map(&:name)).to include("third_party/remoteapis/WORKSPACE")
      end

      it "fetches BUILD from the local_path_override directory" do
        expect(fetched_files.map(&:name)).to include("third_party/remoteapis/BUILD")
      end
    end

    context "when local_path_override directory is inaccessible" do
      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_with_local_override.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module_with_local_override.json"),
            headers: { "content-type" => "application/json" }
          )

        # Mock the local_path_override directory as not found
        stub_request(:get, url + "third_party/remoteapis?ref=sha")
          .to_return(status: 404)

        # Stub other optional config files
        stub_request(:get, url + ".bazelrc?ref=sha").to_return(status: 404)
        stub_request(:get, url + "MODULE.bazel.lock?ref=sha").to_return(status: 404)
        stub_request(:get, url + ".bazelversion?ref=sha").to_return(status: 404)
        stub_request(:get, url + "maven_install.json?ref=sha").to_return(status: 404)
        stub_request(:get, url + "BUILD?ref=sha").to_return(status: 404)
        stub_request(:get, url + "BUILD.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_root_build.json"),
            headers: { "content-type" => "application/json" }
          )

        allow(Dependabot.logger).to receive(:warn)
      end

      it "logs a warning about the inaccessible directory" do
        fetched_files
        expect(Dependabot.logger).to have_received(:warn).with(
          %r{Skipping inaccessible directory 'third_party/remoteapis'}
        )
      end

      it "continues fetching other files" do
        expect(fetched_files.map(&:name)).to include("MODULE.bazel")
      end
    end
  end

  describe "fetching downloader_config files" do
    subject(:fetched_files) { file_fetcher_instance.fetch_files }

    context "with a .bazelrc file containing downloader_config" do
      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_with_downloader_config.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + "MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module_file.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + ".bazelrc?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_bazelrc_with_downloader.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + "downloader.cfg?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_downloader_config.json"),
            headers: { "content-type" => "application/json" }
          )

        # Stub other optional config files
        stub_request(:get, url + "MODULE.bazel.lock?ref=sha").to_return(status: 404)
        stub_request(:get, url + ".bazelversion?ref=sha").to_return(status: 404)
        stub_request(:get, url + "maven_install.json?ref=sha").to_return(status: 404)
        stub_request(:get, url + "BUILD?ref=sha").to_return(status: 404)
        stub_request(:get, url + "BUILD.bazel?ref=sha").to_return(status: 404)
      end

      it "fetches the downloader config file" do
        expect(fetched_files.map(&:name)).to include("downloader.cfg")
      end

      it "includes MODULE.bazel and .bazelrc" do
        expect(fetched_files.map(&:name)).to include("MODULE.bazel", ".bazelrc")
      end
    end

    context "when downloader_config file is missing" do
      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_with_downloader_config.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + "MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module_file.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + ".bazelrc?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_bazelrc_with_downloader.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + "downloader.cfg?ref=sha")
          .to_return(status: 404)

        # Stub other optional config files
        stub_request(:get, url + "MODULE.bazel.lock?ref=sha").to_return(status: 404)
        stub_request(:get, url + ".bazelversion?ref=sha").to_return(status: 404)
        stub_request(:get, url + "maven_install.json?ref=sha").to_return(status: 404)
        stub_request(:get, url + "BUILD?ref=sha").to_return(status: 404)
        stub_request(:get, url + "BUILD.bazel?ref=sha").to_return(status: 404)
      end

      it "logs a warning when downloader config file is not found" do
        allow(Dependabot.logger).to receive(:warn)
        fetched_files
        expect(Dependabot.logger).to have_received(:warn).with(
          "Downloader config file 'downloader.cfg' referenced in .bazelrc but not found in repository"
        )
      end

      it "continues fetching other files successfully" do
        expect(fetched_files.map(&:name)).to include("MODULE.bazel", ".bazelrc")
        expect(fetched_files.map(&:name)).not_to include("downloader.cfg")
      end
    end

    context "when .bazelrc is not present" do
      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + "MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module_file.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + ".bazelrc?ref=sha").to_return(status: 404)
      end

      it "does not attempt to fetch downloader config files" do
        expect(fetched_files.map(&:name)).not_to include("downloader.cfg")
      end
    end
  end

  describe "fetching include() statements" do
    subject(:fetched_files) { file_fetcher_instance.fetch_files }

    context "with MODULE.bazel containing include() statements" do
      let(:deps_dir_listing) do
        [{ "name" => "dependencies.MODULE.bazel", "path" => "deps/dependencies.MODULE.bazel", "type" => "file" },
         { "name" => "BUILD.bazel", "path" => "deps/BUILD.bazel", "type" => "file" }].to_json
      end
      let(:tools_dir_listing) do
        [{ "name" => "build.MODULE.bazel", "path" => "tools/build.MODULE.bazel", "type" => "file" },
         { "name" => "BUILD.bazel", "path" => "tools/BUILD.bazel", "type" => "file" }].to_json
      end

      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_with_includes.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module_with_includes.json"),
            headers: { "content-type" => "application/json" }
          )

        # Mock directory listings for fetch_file_if_present
        stub_request(:get, url + "deps?ref=sha")
          .to_return(
            status: 200,
            body: deps_dir_listing,
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "tools?ref=sha")
          .to_return(
            status: 200,
            body: tools_dir_listing,
            headers: { "content-type" => "application/json" }
          )

        # Mock the included files
        stub_request(:get, url + "deps/dependencies.MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_deps_dependencies_module.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "tools/build.MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_tools_build_module.json"),
            headers: { "content-type" => "application/json" }
          )

        # Mock BUILD files for directories containing included files
        stub_request(:get, url + "deps/BUILD?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + "deps/BUILD.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_deps_build.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "tools/BUILD?ref=sha")
          .to_return(status: 404)

        stub_request(:get, url + "tools/BUILD.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_tools_build.json"),
            headers: { "content-type" => "application/json" }
          )

        # Stub other optional config files
        stub_request(:get, url + ".bazelrc?ref=sha").to_return(status: 404)
        stub_request(:get, url + "MODULE.bazel.lock?ref=sha").to_return(status: 404)
        stub_request(:get, url + ".bazelversion?ref=sha").to_return(status: 404)
        stub_request(:get, url + "maven_install.json?ref=sha").to_return(status: 404)
        stub_request(:get, url + "BUILD?ref=sha").to_return(status: 404)
        stub_request(:get, url + "BUILD.bazel?ref=sha").to_return(status: 404)
      end

      it "fetches the included MODULE.bazel files" do
        expect(fetched_files.map(&:name)).to include(
          "deps/dependencies.MODULE.bazel",
          "tools/build.MODULE.bazel"
        )
      end

      it "fetches BUILD files for directories containing included files" do
        expect(fetched_files.map(&:name)).to include(
          "deps/BUILD.bazel",
          "tools/BUILD.bazel"
        )
      end

      it "includes the main MODULE.bazel file" do
        expect(fetched_files.map(&:name)).to include("MODULE.bazel")
      end

      it "fetches all files needed for bazel mod tidy to succeed" do
        expected_files = [
          "MODULE.bazel",
          "deps/dependencies.MODULE.bazel",
          "tools/build.MODULE.bazel",
          "deps/BUILD.bazel",
          "tools/BUILD.bazel"
        ]
        expect(fetched_files.map(&:name)).to include(*expected_files)
      end
    end

    context "with nested include() statements" do
      let(:deps_dir_listing) do
        [{ "name" => "dependencies.MODULE.bazel", "path" => "deps/dependencies.MODULE.bazel", "type" => "file" },
         { "name" => "BUILD.bazel", "path" => "deps/BUILD.bazel", "type" => "file" },
         { "name" => "java", "path" => "deps/java", "type" => "dir" }].to_json
      end
      let(:tools_dir_listing) do
        [{ "name" => "build.MODULE.bazel", "path" => "tools/build.MODULE.bazel", "type" => "file" },
         { "name" => "BUILD.bazel", "path" => "tools/BUILD.bazel", "type" => "file" }].to_json
      end
      let(:deps_java_dir_listing) do
        [{ "name" => "java_deps.MODULE.bazel", "path" => "deps/java/java_deps.MODULE.bazel", "type" => "file" },
         { "name" => "BUILD.bazel", "path" => "deps/java/BUILD.bazel", "type" => "file" }].to_json
      end

      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_with_includes.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module_with_includes.json"),
            headers: { "content-type" => "application/json" }
          )

        # Mock directory listings for fetch_file_if_present
        stub_request(:get, url + "deps?ref=sha")
          .to_return(
            status: 200,
            body: deps_dir_listing,
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "tools?ref=sha")
          .to_return(
            status: 200,
            body: tools_dir_listing,
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "deps/java?ref=sha")
          .to_return(
            status: 200,
            body: deps_java_dir_listing,
            headers: { "content-type" => "application/json" }
          )

        # Mock the first included file which has a nested include
        stub_request(:get, url + "deps/dependencies.MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_deps_dependencies_module_nested.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "tools/build.MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_tools_build_module.json"),
            headers: { "content-type" => "application/json" }
          )

        # Mock the nested included file
        stub_request(:get, url + "deps/java/java_deps.MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_deps_java_deps_module.json"),
            headers: { "content-type" => "application/json" }
          )

        # Mock BUILD files for directories containing included files
        stub_request(:get, url + "deps/BUILD?ref=sha").to_return(status: 404)
        stub_request(:get, url + "deps/BUILD.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_deps_build.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "tools/BUILD?ref=sha").to_return(status: 404)
        stub_request(:get, url + "tools/BUILD.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_tools_build.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "deps/java/BUILD?ref=sha").to_return(status: 404)
        stub_request(:get, url + "deps/java/BUILD.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_deps_java_build.json"),
            headers: { "content-type" => "application/json" }
          )

        # Stub other optional config files
        stub_request(:get, url + ".bazelrc?ref=sha").to_return(status: 404)
        stub_request(:get, url + "MODULE.bazel.lock?ref=sha").to_return(status: 404)
        stub_request(:get, url + ".bazelversion?ref=sha").to_return(status: 404)
        stub_request(:get, url + "maven_install.json?ref=sha").to_return(status: 404)
        stub_request(:get, url + "BUILD?ref=sha").to_return(status: 404)
        stub_request(:get, url + "BUILD.bazel?ref=sha").to_return(status: 404)
      end

      it "fetches recursively included MODULE.bazel files" do
        expect(fetched_files.map(&:name)).to include(
          "deps/dependencies.MODULE.bazel",
          "deps/java/java_deps.MODULE.bazel"
        )
      end

      it "fetches BUILD files for all directories containing included files" do
        expect(fetched_files.map(&:name)).to include(
          "deps/BUILD.bazel",
          "deps/java/BUILD.bazel"
        )
      end
    end

    context "when included file is missing" do
      let(:deps_dir_listing) do
        [{ "name" => "dependencies.MODULE.bazel", "path" => "deps/dependencies.MODULE.bazel", "type" => "file" },
         { "name" => "BUILD.bazel", "path" => "deps/BUILD.bazel", "type" => "file" }].to_json
      end
      let(:tools_dir_listing) do
        [{ "name" => "BUILD.bazel", "path" => "tools/BUILD.bazel", "type" => "file" }].to_json
      end

      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_with_includes.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module_with_includes.json"),
            headers: { "content-type" => "application/json" }
          )

        # Mock directory listings for fetch_file_if_present
        stub_request(:get, url + "deps?ref=sha")
          .to_return(
            status: 200,
            body: deps_dir_listing,
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "tools?ref=sha")
          .to_return(
            status: 200,
            body: tools_dir_listing,
            headers: { "content-type" => "application/json" }
          )

        # First included file exists
        stub_request(:get, url + "deps/dependencies.MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_deps_dependencies_module.json"),
            headers: { "content-type" => "application/json" }
          )

        # Second included file is missing (not in directory listing)

        # Mock BUILD files
        stub_request(:get, url + "deps/BUILD?ref=sha").to_return(status: 404)
        stub_request(:get, url + "deps/BUILD.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_deps_build.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "tools/BUILD?ref=sha").to_return(status: 404)
        stub_request(:get, url + "tools/BUILD.bazel?ref=sha").to_return(status: 404)

        # Stub other optional config files
        stub_request(:get, url + ".bazelrc?ref=sha").to_return(status: 404)
        stub_request(:get, url + "MODULE.bazel.lock?ref=sha").to_return(status: 404)
        stub_request(:get, url + ".bazelversion?ref=sha").to_return(status: 404)
        stub_request(:get, url + "maven_install.json?ref=sha").to_return(status: 404)
        stub_request(:get, url + "BUILD?ref=sha").to_return(status: 404)
        stub_request(:get, url + "BUILD.bazel?ref=sha").to_return(status: 404)
      end

      it "fetches available included files" do
        expect(fetched_files.map(&:name)).to include("deps/dependencies.MODULE.bazel")
      end

      it "continues fetching other files when some includes are missing" do
        expect(fetched_files.map(&:name)).to include("MODULE.bazel")
        expect(fetched_files.map(&:name)).not_to include("tools/build.MODULE.bazel")
      end
    end

    context "when MODULE.bazel has no include() statements" do
      before do
        stub_request(:get, url + "?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + "MODULE.bazel?ref=sha")
          .to_return(
            status: 200,
            body: fixture("github", "contents_bazel_module_file.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, url + ".bazelrc?ref=sha").to_return(status: 404)
        stub_request(:get, url + "BUILD?ref=sha").to_return(status: 404)
        stub_request(:get, url + "BUILD.bazel?ref=sha").to_return(status: 404)
      end

      it "does not attempt to fetch additional included files" do
        expect(fetched_files.map(&:name)).to eq(["MODULE.bazel"])
      end
    end
  end

  describe "module references (cloned repo)" do
    subject(:fetched_files) { file_fetcher_instance.fetch_files }

    let(:file_fetcher_instance) do
      described_class.new(source: source, credentials: [], repo_contents_path: repo_contents_path)
    end
    let(:repo_contents_path) { build_tmp_repo(project_name) }
    let(:directory) { "/" }

    context "with recursive .bzl dependencies via load()" do
      let(:project_name) { "module_with_bzl_extensions" }

      it "fetches .bzl files and their load() dependencies recursively" do
        names = fetched_files.map(&:name)
        expect(names).to include("tools/extensions.bzl")
        expect(names).to include("lib/helpers.bzl")
      end
    end

    context "with Label() references in .bzl files (regression #13718)" do
      let(:project_name) { "module_with_bzl_label_refs" }

      it "does not follow Label() references" do
        names = fetched_files.map(&:name)
        expect(names).to include("java/kotlin-extractor/deps.bzl")
        expect(names).to include("lib/utils.bzl")
        expect(names).not_to include("java/kotlin-extractor/src")
        expect(names).not_to include("tools/template.txt")
      end
    end

    context "with circular .bzl load() dependencies" do
      let(:project_name) { "module_with_circular_bzl" }

      it "does not loop infinitely and fetches both files" do
        names = fetched_files.map(&:name)
        expect(names).to include("a/first.bzl")
        expect(names).to include("b/second.bzl")
      end
    end

    context "with non-file extension attributes and a directory file label" do
      let(:project_name) { "module_with_non_file_extension_attributes" }

      it "ignores unrelated string attributes and directories while fetching supported file references" do
        expect(fetched_files.map(&:name)).to contain_exactly("MODULE.bazel", "Cargo.lock")
      end
    end

    context "with file references in module extension tags" do
      let(:project_name) { "module_with_extension_tag_file_refs" }

      it "fetches the referenced files and BUILD files for their directories" do
        names = fetched_files.map(&:name)
        expect(names).to include(
          "pkg/Package.resolved",
          "pkg/Package.swift",
          "Cargo.lock",
          "Cargo.toml",
          "config/cargo.toml",
          "config/concatenated.toml",
          "config/registries.json",
          "config/rust.lock",
          "deps/extensions.MODULE.bazel",
          "Package.resolved",
          "locks/locks",
          "locks/BUILD.bazel",
          "root_alias/Cargo.toml",
          "root_alias/BUILD.bazel",
          "third_party/rust/Cargo.toml",
          "pkg/BUILD.bazel",
          "config/BUILD.bazel",
          "deps/BUILD.bazel",
          "third_party/BUILD.bazel"
        )
      end

      it "does not fetch files from external repositories as local files" do
        expect(fetched_files.map(&:name)).not_to include("config/external.toml")
      end

      it "resolves included-module labels from the module root, not the included file's directory" do
        expect(fetched_files.map(&:name)).to include("Package.resolved", "Cargo.lock")
        expect(fetched_files.map(&:name)).not_to include("deps/Package.resolved")
      end

      it "follows local BUILD loads and their package BUILD files without repeating files" do
        names = fetched_files.map(&:name)
        expect(names).to include(
          "tools/sub/defs.bzl",
          "tools/helpers.bzl",
          "tools/BUILD.bazel",
          "build_support/rules.bzl",
          "build_support/BUILD.bazel",
          "root_tools/defs.bzl",
          "root_tools/BUILD.bazel"
        )
        expect(names).not_to include("config/BUILD")
        expect(names).to eq(names.uniq)
      end
    end
  end
end
