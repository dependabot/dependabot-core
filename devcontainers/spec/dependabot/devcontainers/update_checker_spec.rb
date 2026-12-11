# typed: false
# Sorbet cannot resolve child-context name and project fixtures. https://srb.help/7003
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/devcontainers/file_parser"
require "dependabot/devcontainers/update_checker"
require_common_spec "update_checkers/shared_examples_for_update_checkers"

RSpec.describe Dependabot::Devcontainers::UpdateChecker do
  let(:dependency) { dependencies.find { |dep| dep.name == name } }
  let(:file_parser) do
    Dependabot::Devcontainers::FileParser.new(
      dependency_files: dependency_files,
      repo_contents_path: repo_contents_path,
      source: nil
    )
  end
  let(:dependencies) do
    file_parser.parse
  end
  let(:raise_on_ignored) { false }
  let(:ignored_versions) { [] }
  let(:security_advisories) { [] }
  let(:dependency_files) { project_dependency_files(project_name, directory: directory) }
  let(:repo_contents_path) { build_tmp_repo(project_name, path: "projects") }
  let(:checker) do
    described_class.new(
      dependency: dependency,
      dependency_files: dependency_files,
      repo_contents_path: repo_contents_path,
      credentials: github_credentials,
      security_advisories: security_advisories,
      ignored_versions: ignored_versions,
      raise_on_ignored: raise_on_ignored,
      update_cooldown: update_cooldown
    )
  end
  let(:update_cooldown) { nil }

  it_behaves_like "an update checker"

  shared_context "when the config is in root" do
    let(:project_name) { "config_in_root" }
    let(:directory) { "/" }
  end

  describe "#up_to_date?" do
    subject { checker.up_to_date? }

    context "when feature is out-of-date" do
      let(:name) { "ghcr.io/codspace/versioning/foo" }

      context "when the config is in root" do
        include_context "when the config is in root"

        it { is_expected.to be_falsey }
      end

      context "when the config is in .devcontainer folder" do
        let(:project_name) { "config_in_dot_devcontainer_folder" }
        let(:directory) { "/.devcontainer" }

        it { is_expected.to be_falsey }
      end
    end

    context "when feature is already up-to-date" do
      let(:name) { "ghcr.io/codspace/versioning/bar" }

      context "when the config is in root" do
        include_context "when the config is in root"

        it { is_expected.to be_truthy }
      end

      context "when the config is in .devcontainer folder" do
        let(:project_name) { "config_in_dot_devcontainer_folder" }
        let(:directory) { "/.devcontainer" }

        it { is_expected.to be_truthy }
      end
    end
  end

  describe "#latest_version" do
    subject(:latest_version) { checker.latest_version.to_s }

    let(:name) { "ghcr.io/codspace/versioning/foo" }
    let(:current_version) { "1.1.0" }

    include_context "when the config is in root"

    context "when all later versions are being ignored" do
      let(:ignored_versions) { ["> #{current_version}"] }

      it { is_expected.to eq(current_version) }

      context "when raise_on_ignored is enabled" do
        let(:raise_on_ignored) { true }

        it "raises an error" do
          expect { latest_version }.to raise_error(Dependabot::AllVersionsIgnored)
        end
      end
    end

    context "when some later versions are not ignored" do
      let(:ignored_versions) { [">= 2.1.0"] }

      it { is_expected.to eq("2.0.0") }

      context "when raise_on_ignored is enabled" do
        let(:raise_on_ignored) { true }

        it { is_expected.to eq("2.0.0") }
      end
    end
  end

  describe "#latest_version with cooldown filter" do
    subject(:latest_version) { checker.latest_version.to_s }

    include_context "when the config is in root"

    let(:devcontainer_url) { "https://ghcr.io/v2/codspace/versioning/foo/manifests/2.11.1" }
    let(:name) { "ghcr.io/codspace/versioning/foo" }
    let(:current_version) { "1.1.0" }
    let(:update_cooldown) do
      Dependabot::Package::ReleaseCooldownOptions.new(
        default_days: 90,
        semver_major_days: 90,
        semver_minor_days: 90,
        semver_patch_days: 90,
        include: [],
        exclude: []
      )
    end

    before do
      allow(Time).to receive(:now).and_return(Time.parse("2024-01-01T17:30:00.000Z"))

      # stubbing the token request and devcontainer metadata
      stub_request(:get, "https://ghcr.io/token?scope=repository:codspace/versioning/foo:pull&service=ghcr.io")
        .to_return(status: 200, body: fixture("projects/cooldown", "token.json"))
      stub_request(:get, devcontainer_url).to_return(
        status: 200, body: fixture("projects/cooldown", "package_metadata.json")
      )
    end

    after do
      Dependabot::Experiments.reset!
    end

    context "when latest version is required with cooldown applied" do
      it { is_expected.to eq("2.11.0") }
    end
  end

  describe "#updated_requirements" do
    subject(:updated_requirements) { checker.updated_requirements }

    let(:dependency) do
      Dependabot::Dependency.new(
        name: "ghcr.io/devcontainers/features/docker-outside-of-docker",
        version: "1.9.1",
        requirements: [{
          file: ".devcontainer/devcontainer.json",
          requirement: "1",
          groups: ["feature"],
          source: nil
        }],
        package_manager: "devcontainers"
      )
    end
    let(:checker) do
      described_class.new(
        dependency: dependency,
        dependency_files: [],
        repo_contents_path: nil,
        credentials: github_credentials,
        security_advisories: [],
        ignored_versions: [],
        raise_on_ignored: false
      )
    end

    context "when published tags include precision-matching tags" do
      before do
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
          .and_return('{"publishedTags": ["1", "1.9.1", "1.10.0", "2", "2.0.0"]}')
      end

      it "returns the latest version at the same precision" do
        expect(updated_requirements.first[:requirement]).to eq("2")
        expect(checker.latest_version.to_s).to eq("2.0.0")
      end

      context "with additional requirement payload" do
        before do
          dependency.requirements.first[:source] = { "type" => "feature", "custom" => "source" }
          dependency.requirements.first[:metadata] = { "custom" => "metadata" }
          dependency.requirements.first[:custom] = "top-level"
        end

        it "preserves the full requirement payload and nested key style" do
          requirement = updated_requirements.first

          expect(requirement[:custom]).to eq("top-level")
          expect(requirement.metadata).to eq({ "custom" => "metadata" })
          expect(requirement.source_hash).to eq({ "type" => "feature", "custom" => "source" })
        end
      end

      context "with a malformed requirement" do
        before { dependency.requirements.first[:requirement] = 123 }

        it "raises a type error" do
          expect { updated_requirements }
            .to raise_error(TypeError, "requirement must be a string, :unfixable, or nil")
        end
      end
    end

    context "when published tags only include full semver without precision-matching tags (minor update)" do
      before do
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
          .and_return('{"publishedTags": ["1.9.1", "1.10.0"]}')
      end

      it "preserves the major-only pin by truncating the latest version" do
        expect(updated_requirements.first[:requirement]).to eq("1")
        expect(checker.latest_version.to_s).to eq("1.10.0")
      end
    end

    context "when published tags only include full semver without precision-matching tags (major bump)" do
      before do
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
          .and_return('{"publishedTags": ["1.9.1", "2.0.0"]}')
      end

      it "updates the major-only pin to the new major by truncating" do
        expect(updated_requirements.first[:requirement]).to eq("2")
        expect(checker.latest_version.to_s).to eq("2.0.0")
      end
    end

    context "when there are no published tags" do
      before do
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
          .and_return('{"publishedTags": []}')
      end

      it "keeps the original requirement instead of emitting a nil requirement" do
        expect(updated_requirements.first[:requirement]).to eq("1")
      end
    end

    context "when the feature is referenced without a version tag" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "ghcr.io/devcontainers/features/docker-outside-of-docker",
          version: nil,
          requirements: [{
            file: ".devcontainer/devcontainer.json",
            requirement: nil,
            groups: ["feature"],
            source: nil
          }],
          package_manager: "devcontainers"
        )
      end

      it "leaves the untagged requirement unchanged instead of raising" do
        expect { updated_requirements }.not_to raise_error
        expect(updated_requirements.first[:requirement]).to be_nil
      end
    end

    ["latest", "dev-3.12"].each do |tag|
      context "when the feature is referenced with the non-version tag #{tag}" do
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "ghcr.io/devcontainers/features/docker-outside-of-docker",
            version: nil,
            requirements: [{
              file: ".devcontainer/devcontainer.json",
              requirement: tag,
              groups: ["feature"],
              source: nil
            }],
            package_manager: "devcontainers"
          )
        end

        it "leaves the tag unchanged without raising" do
          expect(checker.up_to_date?).to be(true)
          expect(updated_requirements.first[:requirement]).to eq(tag)
        end
      end
    end
  end
end
