# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/flux_helmrelease/file_fetcher"
require_common_spec "file_fetchers/shared_examples_for_file_fetchers"

RSpec.describe Dependabot::FluxHelmrelease::FileFetcher do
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
  let(:directory) { "/" }
  let(:source) do
    Dependabot::Source.new(
      provider: "github",
      repo: "example/repo",
      directory: directory
    )
  end
  let(:project) { "gitops" }
  let(:repo_contents_path) { build_tmp_repo(project) }
  let(:allow_beta_ecosystems) { true }
  let(:file_fetcher_instance) do
    described_class.new(
      source: source,
      credentials: credentials,
      repo_contents_path: repo_contents_path
    )
  end

  before do
    allow(file_fetcher_instance).to receive_messages(
      clone_repo_contents: repo_contents_path,
      allow_beta_ecosystems?: allow_beta_ecosystems
    )
  end

  after do
    FileUtils.rm_rf(repo_contents_path)
  end

  it_behaves_like "a dependency file fetcher"

  describe ".required_files_in?" do
    it "accepts YAML files" do
      expect(described_class.required_files_in?(%w(release.yaml))).to be true
      expect(described_class.required_files_in?(%w(apps/release.yml))).to be true
    end

    it "rejects other files" do
      expect(described_class.required_files_in?(%w(README.md))).to be false
    end
  end

  describe "#files" do
    subject(:file_names) { file_fetcher_instance.files.map(&:name) }

    it "fetches Flux manifests from the whole directory tree" do
      expect(file_names).to contain_exactly(
        "apps/podinfo/release.yaml",
        "infrastructure/sources/podinfo.yml",
        "infrastructure/sources/podinfo-oci.yaml"
      )
    end

    context "with a subdirectory configured" do
      let(:directory) { "/apps" }

      it "only fetches manifests below it" do
        expect(file_names).to contain_exactly("podinfo/release.yaml")
      end
    end

    context "when the directory has no HelmRelease manifests" do
      let(:project) { "repository_only" }

      it "raises a helpful error" do
        expect { file_fetcher_instance.files }
          .to raise_error(Dependabot::DependencyFileNotFound, /Flux HelmRelease manifest/)
      end
    end

    context "when beta ecosystems are not enabled" do
      let(:allow_beta_ecosystems) { false }

      it "raises an error" do
        expect { file_fetcher_instance.files }
          .to raise_error(Dependabot::DependencyFileNotFound, /currently in beta/)
      end
    end
  end
end
