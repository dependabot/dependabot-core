# typed: false
# Sorbet cannot resolve methods inside the generated RSpec contexts.
# frozen_string_literal: true

require "spec_helper"

root = File.expand_path("../../../../..", __dir__)
# Docker names the updater checkout dependabot-updater.
updater_dir = File.join(root, File.directory?(File.join(root, "updater")) ? "updater" : "dependabot-updater")
$LOAD_PATH.unshift(File.join(updater_dir, "lib"))

require "dependabot/python"
require "dependabot/dependency_snapshot"
require "dependabot/updater/error_handler"
require "dependabot/updater/operations/create_group_update_pull_request"
require "dependabot/updater/operations/create_security_update_pull_request"
require "dependabot/updater/operations/update_all_versions"

RSpec.describe Dependabot::Updater::Operations::CreateGroupUpdatePullRequest do
  let(:constraints) { "pydantic==2.13.5\npydantic-core==2.46.5\n" }
  let(:pyproject) { "[project]\nname = 'example'\nversion = '0.1.0'\ndependencies = ['pydantic']\n" }
  let(:groups) { [group("coupled", ["pydantic*"])] }
  let(:advisories) { [] }
  let(:allowed) { [{ "dependency-type" => "direct", "update-type" => "all" }] }
  let(:job) do
    Dependabot::Job.new_update_job(
      job_id: "1",
      job_definition: {
        "job" => {
          "allowed-updates" => allowed,
          "dependency-groups" => groups,
          "dependencies" => (advisories.map { |entry| entry.fetch("dependency-name") } if advisories.any?),
          "existing-pull-requests" => [],
          "ignore-conditions" => [],
          "lockfile-only" => false,
          "package-manager" => "pip",
          "requirements-update-strategy" => "bump_versions",
          "security-advisories" => advisories,
          "security-updates-only" => advisories.any?,
          "source" => { "provider" => "github", "repo" => "test/example", "directory" => "/" },
          "update-subdependencies" => false,
          "updating-a-pull-request" => false
        }
      }
    )
  end
  let(:snapshot) do
    files = [
      Dependabot::DependencyFile.new(name: "constraints.txt", content: constraints),
      Dependabot::DependencyFile.new(name: "pyproject.toml", content: pyproject)
    ]
    Dependabot::DependencySnapshot.create_from_job_definition(
      job: job, fetched_files: Dependabot::FetchedFiles.new(base_commit_sha: "test", dependency_files: files)
    )
  end
  let(:service) do
    instance_double(
      Dependabot::Service,
      create_pull_request: nil,
      record_ecosystem_meta: nil,
      record_cooldown_meta: nil,
      record_update_job_error: nil,
      increment_metric: nil
    )
  end
  let(:error_handler) { instance_double(Dependabot::Updater::ErrorHandler) }

  before do
    stub_releases("pydantic", %w(2.13.5 2.14.4))
    stub_releases("pydantic-core", %w(2.46.5 2.49.0 2.50.5 2.51.0))
    stub_metadata("pydantic", "2.13.5", ["pydantic-core (==2.46.5)"])
    stub_metadata("pydantic", "2.14.4", ["pydantic-core==2.50.5"])
    %w(2.46.5 2.49.0 2.50.5 2.51.0).each { |version| stub_metadata("pydantic-core", version, []) }
  end

  it "updates both pins to compatible versions in one PR, not the latest companion release" do
    run_updates

    expect(service).to have_received(:create_pull_request).once do |change, _|
      expect(change.updated_dependencies.map { |dep| [dep.name, dep.version] })
        .to contain_exactly(["pydantic", "2.14.4"], ["pydantic-core", "2.50.5"])
      expect(updated_constraints(change)).to eq("pydantic==2.14.4\npydantic-core==2.50.5\n")
    end
  end

  context "with the parent also pinned in pyproject.toml" do
    let(:pyproject) { super().sub("'pydantic'", "'pydantic==2.13.5'") }

    it "validates the pins the grouped change will write" do
      run_updates

      expect(service).to have_received(:create_pull_request).once do |change, _|
        expect(updated_constraints(change)).to eq("pydantic==2.14.4\npydantic-core==2.50.5\n")
        expect(change.updated_dependency_files.find { |file| file.name == "pyproject.toml" }.content)
          .to include("pydantic==2.14.4")
      end
    end
  end

  context "with no group" do
    let(:groups) { [] }

    it "does not propose incompatible standalone bumps" do
      run_updates

      expect(service).not_to have_received(:create_pull_request)
    end

    context "when candidate metadata fails and another peer lookup fails" do
      let(:constraints) { "#{super()}requests==2.31.0\n" }
      let(:allowed) { %w(pydantic pydantic-core).map { |name| { "dependency-name" => name, "update-type" => "all" } } }

      it "blocks the unchecked candidate and shares optional peer metadata across checkers" do
        candidate = stub_request(:get, "https://pypi.org/pypi/pydantic/2.14.4/json/").to_return(status: 503)
        peer = stub_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/").to_return(status: 503)
        stub_metadata("pydantic", "2.13.5", [])

        run_updates

        expect(service).to have_received(:create_pull_request).once do |change, _|
          expect(change.updated_dependencies.map(&:name)).to eq(["pydantic-core"])
        end
        expect(candidate).to have_been_requested.once
        expect(peer).to have_been_requested.once
      end
    end

    context "with an arbitrary equality pin" do
      let(:constraints) { super().sub("pydantic==", "pydantic===") }

      it "still enforces the pinned parent's requirement" do
        run_updates

        expect(service).not_to have_received(:create_pull_request)
      end
    end

    {
      "an optional dependency" => "[project.optional-dependencies]\nfeature",
      "a dependency group" => "[dependency-groups]\ndev"
    }.each do |description, section|
      context "with the parent pinned in #{description}" do
        let(:constraints) { "pydantic-core==2.46.5\n" }
        let(:pyproject) { "#{super()}\n#{section} = ['pydantic===2.13.5']\n" }
        let(:allowed) { [{ "dependency-name" => "pydantic-core", "update-type" => "all" }] }

        it "blocks the companion bump" do
          run_updates

          expect(service).not_to have_received(:create_pull_request)
        end
      end
    end
  end

  context "with separate groups" do
    let(:groups) { %w(pydantic pydantic-core).map { |name| group(name, [name]) } }

    it "does not apply part of the update to either group" do
      run_updates

      expect(service).not_to have_received(:create_pull_request)
    end
  end

  context "with grouped security updates" do
    let(:advisories) { [advisory("pydantic", "<2.14.4")] }
    let(:excluded) { [] }
    let(:groups) { [group("security", ["*"], excluded: excluded, applies_to: "security-updates")] }

    it "includes the required companion even when it is not vulnerable" do
      run_updates

      expect(service).to have_received(:create_pull_request).once do |change, _|
        expect(updated_constraints(change)).to eq("pydantic==2.14.4\npydantic-core==2.50.5\n")
        expect(change.updated_dependencies.map(&:name)).to contain_exactly("pydantic", "pydantic-core")
      end
    end

    context "with the companion excluded" do
      let(:excluded) { ["pydantic-core"] }

      it "reports the fix as blocked rather than opening a partial PR" do
        run_updates

        expect(service).not_to have_received(:create_pull_request)
        expect(service).to have_received(:record_update_job_error).once
      end
    end

    context "with an unrelated metadata outage" do
      let(:constraints) { "#{super()}idna==3.6\nrequests==2.31.0\n" }
      let(:advisories) { super() + [advisory("idna", "<3.7")] }
      let(:unavailable_metadata) do
        stub_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/").to_return(status: 503)
      end

      before do
        stub_releases("idna", %w(3.6 3.7))
        stub_metadata("idna", "3.6", [])
        stub_metadata("idna", "3.7", [])
        unavailable_metadata
        allow(Dependabot.logger).to receive(:warn).and_call_original
      end

      it "includes all three updates and only fetches the failing release metadata once" do
        run_updates

        expect(service).to have_received(:create_pull_request).once do |change, _|
          expect(change.updated_dependencies.map(&:name)).to contain_exactly("pydantic", "pydantic-core", "idna")
          expect(updated_constraints(change).lines).to contain_exactly(
            "pydantic==2.14.4\n", "pydantic-core==2.50.5\n", "idna==3.7\n", "requests==2.31.0\n"
          )
        end
        expect(unavailable_metadata).to have_been_requested.once
        expect(Dependabot.logger).to have_received(:warn).with(a_string_including("503", "requests@2.31.0")).once
      end

      context "with only idna targeted" do
        let(:advisories) { [advisory("idna", "<3.7")] }
        let(:groups) { [] }

        it "still publishes the idna fix" do
          run_updates

          expect(service).to have_received(:create_pull_request).once do |change, _|
            expect(change.updated_dependencies.map(&:name)).to eq(["idna"])
            expect(updated_constraints(change)).to eq(constraints.sub("idna==3.6", "idna==3.7"))
          end
          expect(unavailable_metadata).to have_been_requested.once
          expect(Dependabot.logger).to have_received(:warn).with(a_string_including("503", "requests@2.31.0")).once
        end
      end
    end
  end

  def run_updates
    args = { service: service, job: job, dependency_snapshot: snapshot, error_handler: error_handler }
    snapshot.groups.each do |dependency_group|
      Dependabot::Updater::Operations::CreateGroupUpdatePullRequest.new(**args, group: dependency_group).perform
    end
    if job.security_updates_only?
      Dependabot::Updater::Operations::CreateSecurityUpdatePullRequest.new(**args).perform if snapshot.groups.empty?
    else
      Dependabot::Updater::Operations::UpdateAllVersions.new(**args).perform
    end
  end

  def group(name, patterns, excluded: [], applies_to: "version-updates")
    rules = { "patterns" => patterns, "exclude-patterns" => excluded }
    { "name" => name, "applies-to" => applies_to, "rules" => rules }
  end

  def updated_constraints(change)
    change.updated_dependency_files.find { |file| file.name == "constraints.txt" }.content
  end

  def advisory(name, range)
    { "dependency-name" => name, "affected-versions" => [range], "patched-versions" => [] }
  end

  def stub_releases(name, versions)
    package = name.tr("-", "_")
    links = versions.map { |version| %(<a href="#{package}-#{version}.tar.gz">#{package}-#{version}.tar.gz</a>) }
    stub_request(:get, "https://pypi.org/pypi/#{name}/json/").to_return(status: 404)
    stub_request(:get, "https://pypi.org/simple/#{name}/").to_return(status: 200, body: links.join("\n"))
  end

  def stub_metadata(name, version, requirements)
    stub_request(:get, "https://pypi.org/pypi/#{name}/#{version}/json/")
      .to_return(status: 200, body: { info: { requires_dist: requirements } }.to_json)
  end
end
