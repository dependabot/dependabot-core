# typed: false
# frozen_string_literal: true

require "spec_helper"
require "support/dummy_pkg_helpers"
require "support/dependency_file_helpers"
require "support/multiple_locked_versions_context"

require "dependabot/dependency_change"
require "dependabot/dependency_snapshot"
require "dependabot/service"
require "dependabot/updater/error_handler"
require "dependabot/updater/operations/update_all_versions"
require "dependabot/dependency_change_builder"
require "dependabot/environment"
require "dependabot/ecosystem"
require "dependabot/notices"
require "dependabot/notices_helpers"

require "dependabot/bundler"

RSpec.describe Dependabot::Updater::Operations::UpdateAllVersions do
  include DependencyFileHelpers
  include DummyPkgHelpers

  subject(:perform) { update_all_versions.perform }

  let(:update_all_versions) do
    described_class.new(
      service: mock_service,
      job: job,
      dependency_snapshot: dependency_snapshot,
      error_handler: mock_error_handler
    )
  end

  let(:mock_service) do
    instance_double(
      Dependabot::Service,
      increment_metric: nil,
      record_update_job_error: nil,
      create_pull_request: nil,
      record_update_job_warning: nil,
      record_ecosystem_meta: nil,
      record_cooldown_meta: nil
    )
  end

  let(:mock_error_handler) { instance_double(Dependabot::Updater::ErrorHandler) }

  let(:job_definition) do
    job_definition_fixture("bundler/version_updates/pull_request_simple")
  end

  let(:job) do
    Dependabot::Job.new_update_job(
      job_id: "1558782000",
      job_definition:
    )
  end

  let(:dependency_snapshot) do
    Dependabot::DependencySnapshot.create_from_job_definition(
      job: job,
      fetched_files:
    )
  end

  let(:ecosystem) do
    Dependabot::Ecosystem.new(
      name: "bundler",
      package_manager: package_manager
    )
  end

  let(:package_manager) do
    DummyPkgHelpers::StubPackageManager.new(
      name: "bundler",
      version: package_manager_version,
      deprecated_versions: deprecated_versions,
      supported_versions: supported_versions
    )
  end

  let(:package_manager_version) { "2" }
  let(:supported_versions) { %w(2 3) }
  let(:deprecated_versions) { %w(1) }

  let(:fetched_files) do
    Dependabot::FetchedFiles.new(base_commit_sha: "mock-sha", dependency_files:)
  end

  let(:dependency_files) do
    original_bundler_files(fixture: "bundler_simple")
  end

  let(:dependency) do
    Dependabot::Dependency.new(
      name: "dummy-pkg-a",
      version: "4.0.0",
      requirements: [{
        file: "Gemfile",
        requirement: "~> 4.0.0",
        groups: ["default"],
        source: nil
      }],
      package_manager: "bundler",
      metadata: { all_versions: ["4.0.0"] }
    )
  end

  let(:stub_update_checker) do
    instance_double(
      Dependabot::UpdateCheckers::Base,
      vulnerable?: true,
      latest_version: "2.3.0",
      version_class: Gem::Version,
      lowest_resolvable_security_fix_version: "2.3.0",
      lowest_security_fix_version: "2.0.0",
      conflicting_dependencies: [],
      up_to_date?: false,
      updated_dependencies: [dependency],
      dependency: dependency,
      requirements_unlocked_or_can_be?: true,
      can_update?: true
    )
  end

  let(:stub_update_checker_class) do
    class_double(
      Dependabot::Bundler::UpdateChecker,
      new: stub_update_checker
    )
  end

  let(:stub_dependency_change) do
    instance_double(
      Dependabot::DependencyChange,
      updated_dependencies: [dependency],
      updated_dependency_files: dependency_files,
      should_replace_existing_pr?: false,
      grouped_update?: false,
      matches_existing_pr?: false
    )
  end

  let(:warning_deprecation_notice) do
    Dependabot::Notice.new(
      mode: "WARN",
      type: "bundler_deprecated_warn",
      package_manager_name: "bundler",
      title: "Package manager deprecation notice",
      description: "Dependabot will stop supporting `bundler v1`!\n" \
                   "\n\nPlease upgrade to one of the following versions: `v2`, or `v3`.\n",
      show_in_pr: true,
      show_alert: true
    )
  end

  before do
    allow(Dependabot::UpdateCheckers).to receive(
      :for_package_manager
    ).and_return(stub_update_checker_class)
    allow(Dependabot::DependencyChangeBuilder).to receive(
      :create_from
    ).and_return(stub_dependency_change)
    allow(dependency_snapshot).to receive_messages(
      ecosystem: ecosystem,
      notices: [
        warning_deprecation_notice
      ]
    )
  end

  after do
    Dependabot::Experiments.reset!
  end

  describe "#perform" do
    before do
      allow(dependency_snapshot).to receive(
        :dependencies
      ).and_return([dependency])
      allow(job).to receive(:package_manager).and_return("bundler")
    end

    context "when an error occurs" do
      let(:error) { StandardError.new("error") }

      before do
        allow(update_all_versions).to receive(
          :check_and_create_pull_request
        ).and_raise(error)
      end

      it "handles the error with the error handler" do
        expect(mock_error_handler).to receive(
          :handle_dependency_error
        ).with(error: error, dependency: dependency)
        perform
      end
    end

    context "when no error occurs" do
      before do
        allow(update_all_versions).to receive(
          :check_and_create_pull_request
        )
      end

      it "does not handle any error" do
        expect(mock_error_handler).not_to receive(
          :handle_dependency_error
        )
        perform
      end
    end

    context "when package manager version is deprecated" do
      let(:package_manager_version) { "1" }

      it "creates a pull request" do
        expect(update_all_versions).to receive(:check_and_create_pull_request).with(dependency).and_call_original
        expect(mock_service).to receive(:record_update_job_warning).with(
          warn_type: warning_deprecation_notice.type,
          warn_title: warning_deprecation_notice.title,
          warn_description: warning_deprecation_notice.description
        )
        expect(update_all_versions).to receive(:create_pull_request).with(stub_dependency_change)
        perform
      end
    end

    context "when package manager version is not deprecated" do
      let(:package_manager_version) { "2" }

      it "creates a pull request" do
        expect(update_all_versions).to receive(:check_and_create_pull_request).with(dependency).and_call_original
        expect(update_all_versions).to receive(:create_pull_request).with(stub_dependency_change)
        perform
      end
    end

    context "when all versions are ignored only on the resolvable-version path" do
      # Regression: the cooldown fallback can let the `all_versions_ignored?` guard pass
      # (latest_version returns the current version) while `can_update?` still raises
      # AllVersionsIgnored via a different finder. Driving `perform` exercises the real
      # per-dependency error handling, so it proves the run is not halted for non-security
      # jobs and that AllVersionsIgnored still bubbles to the handler for security jobs.
      let(:other_dependency) do
        Dependabot::Dependency.new(
          name: "dummy-pkg-b",
          version: "1.0.0",
          requirements: [{ file: "Gemfile", requirement: "~> 1.0.0", groups: ["default"], source: nil }],
          package_manager: "bundler",
          metadata: { all_versions: ["1.0.0"] }
        )
      end

      before do
        allow(Dependabot::Environment).to receive(:deterministic_updates?).and_return(true)
        allow(dependency_snapshot).to receive_messages(
          dependencies: [dependency, other_dependency],
          allowed_dependencies: [dependency, other_dependency],
          ungrouped_dependencies: [dependency, other_dependency]
        )
        allow(stub_update_checker).to receive_messages(up_to_date?: false, requirements_unlocked_or_can_be?: true)
        allow(stub_update_checker).to receive(:can_update?).and_raise(Dependabot::AllVersionsIgnored)
        allow(job).to receive_messages(blocked_versions_for?: false, existing_pull_requests: [])
      end

      context "when the job is not a security update" do
        before { allow(job).to receive(:security_updates_only?).and_return(false) }

        it "skips every ignored dependency without raising, erroring, or opening a PR" do
          expect(mock_error_handler).not_to receive(:handle_dependency_error)
          expect(update_all_versions).not_to receive(:create_pull_request)

          expect { perform }.not_to raise_error
        end
      end

      context "when the job is a security update" do
        before { allow(job).to receive(:security_updates_only?).and_return(true) }

        it "still surfaces AllVersionsIgnored through the run-level error handler" do
          allow(mock_error_handler).to receive(:handle_dependency_error)

          perform

          expect(mock_error_handler).to have_received(:handle_dependency_error)
            .with(hash_including(error: an_instance_of(Dependabot::AllVersionsIgnored)))
            .at_least(:once)
        end
      end
    end

    context "when all versions are ignored only on updated_dependencies" do
      # Regression: even after `can_update?` succeeds, `updated_dependencies` can still raise
      # AllVersionsIgnored when the resolvable-version finder ignores every candidate. Driving
      # `perform` proves a non-security run is not halted and that AllVersionsIgnored still
      # bubbles to the handler for security jobs.
      let(:other_dependency) do
        Dependabot::Dependency.new(
          name: "dummy-pkg-b",
          version: "1.0.0",
          requirements: [{ file: "Gemfile", requirement: "~> 1.0.0", groups: ["default"], source: nil }],
          package_manager: "bundler",
          metadata: { all_versions: ["1.0.0"] }
        )
      end

      before do
        allow(Dependabot::Environment).to receive(:deterministic_updates?).and_return(true)
        allow(dependency_snapshot).to receive_messages(
          dependencies: [dependency, other_dependency],
          allowed_dependencies: [dependency, other_dependency],
          ungrouped_dependencies: [dependency, other_dependency]
        )
        allow(stub_update_checker).to receive_messages(
          up_to_date?: false,
          requirements_unlocked_or_can_be?: true,
          can_update?: true
        )
        allow(stub_update_checker).to receive(:updated_dependencies).and_raise(Dependabot::AllVersionsIgnored)
        allow(job).to receive_messages(blocked_versions_for?: false, existing_pull_requests: [])
      end

      context "when the job is not a security update" do
        before { allow(job).to receive(:security_updates_only?).and_return(false) }

        it "skips every ignored dependency without raising, erroring, or opening a PR" do
          expect(mock_error_handler).not_to receive(:handle_dependency_error)
          expect(update_all_versions).not_to receive(:create_pull_request)

          expect { perform }.not_to raise_error

          # Both dependencies are processed: the loop is not abandoned after the first skip.
          expect(stub_update_checker).to have_received(:updated_dependencies).twice
        end
      end

      context "when the job is a security update" do
        before { allow(job).to receive(:security_updates_only?).and_return(true) }

        it "still surfaces AllVersionsIgnored through the run-level error handler" do
          allow(mock_error_handler).to receive(:handle_dependency_error)

          perform

          expect(mock_error_handler).to have_received(:handle_dependency_error)
            .with(hash_including(error: an_instance_of(Dependabot::AllVersionsIgnored)))
            .at_least(:once)
        end
      end
    end
  end

  describe "#check_and_create_pull_request" do
    before do
      allow(dependency).to receive(:all_versions).and_return(
        ["4.0.0", "4.1.0", "4.2.0"]
      )
      allow(job).to receive(:package_manager).and_return("bundler")
    end

    context "when checker is up to date" do
      before do
        allow(stub_update_checker).to receive_messages(
          up_to_date?: true
        )
        allow(update_all_versions).to receive(:all_versions_ignored?).and_return(false)
      end

      it "logs that no update is needed" do
        expect(update_all_versions).to receive(:log_up_to_date).with(dependency)
        update_all_versions.send(:check_and_create_pull_request, dependency)
      end
    end

    context "when a pull request already exists for the latest version" do
      before do
        allow(stub_update_checker).to receive_messages(
          up_to_date?: false,
          latest_version: Gem::Version.new("2.0.1")
        )
        allow(update_all_versions).to receive_messages(
          all_versions_ignored?: false,
          pr_exists_for_latest_version?: true
        )
        allow(job).to receive(
          :existing_pull_requests
        ).and_return([
          Dependabot::PullRequest.new(
            [
              Dependabot::PullRequest::Dependency.new(
                name: "dummy-pkg-a",
                version: "2.0.1"
              )
            ],
            pr_number: 123
          )
        ])
      end

      it "does not create a pull request" do
        expect(update_all_versions).not_to receive(:create_pull_request)
        update_all_versions.send(:check_and_create_pull_request, dependency)
      end
    end

    context "when requirements update is not possible" do
      before do
        allow(stub_update_checker).to receive_messages(
          up_to_date?: false,
          requirements_unlocked_or_can_be?: false
        )
        allow(stub_update_checker).to receive(
          :can_update?
        ).with(requirements_to_unlock: :none).and_return(false)
        allow(update_all_versions).to receive(:all_versions_ignored?).and_return(false)
      end

      it "logs that no update is possible" do
        allow(Dependabot.logger).to receive(:info).and_call_original
        expect(Dependabot.logger).to receive(:info).with("Checking if dummy-pkg-a 4.0.0 needs updating").ordered
        expect(Dependabot.logger).to receive(:info).with("No update possible for dummy-pkg-a 4.0.0").ordered

        update_all_versions.send(:check_and_create_pull_request, dependency)
      end
    end

    context "when no dependencies are updated" do
      before do
        allow(stub_update_checker).to receive_messages(
          up_to_date?: false,
          requirements_unlocked_or_can_be?: true,
          updated_dependencies: []
        )
        allow(update_all_versions).to receive(:all_versions_ignored?).and_return(false)
      end

      it "raises an error" do
        expect do
          update_all_versions.send(:check_and_create_pull_request, dependency)
        end.to raise_error(
          RuntimeError,
          "Dependabot found some dependency requirements to unlock, yet it failed to update any dependencies"
        )
      end
    end

    context "when no existing pull request matches the updated dependencies" do
      before do
        allow(stub_update_checker).to receive_messages(
          up_to_date?: false,
          requirements_unlocked_or_can_be?: true,
          updated_dependencies: [dependency]
        )
        allow(update_all_versions).to receive_messages(
          all_versions_ignored?: false,
          existing_pull_request: false
        )
        allow(Dependabot::DependencyChangeBuilder).to receive(
          :create_from
        ).and_return(stub_dependency_change)
      end

      it "creates a pull request" do
        expect(update_all_versions).to receive(:create_pull_request).with(
          stub_dependency_change
        )
        update_all_versions.send(:check_and_create_pull_request, dependency)
      end
    end

    context "when a group is waiting on the dependency's update type" do
      let(:group) do
        Dependabot::DependencyGroup.new(name: "minor-and-patch", rules: { "update-types" => %w(minor patch) })
      end

      before do
        allow(stub_update_checker).to receive_messages(
          up_to_date?: false,
          requirements_unlocked_or_can_be?: true,
          updated_dependencies: [dependency]
        )
        allow(update_all_versions).to receive_messages(
          all_versions_ignored?: false,
          existing_pull_request: false
        )
        allow(Dependabot::DependencyChangeBuilder).to receive(:create_from).and_return(stub_dependency_change)
        allow(dependency_snapshot).to receive(:groups_deferred_by_semver_rules)
          .with("dummy-pkg-a").and_return([group])
      end

      context "when the group's update-types reject the available update" do
        before do
          # The dependency is at 4.0.0, so this is a major update the group does not accept.
          allow(stub_update_checker).to receive(:latest_version).and_return(Gem::Version.new("5.0.0"))
        end

        it "creates an individual pull request" do
          expect(update_all_versions).to receive(:create_pull_request).with(stub_dependency_change)
          update_all_versions.send(:check_and_create_pull_request, dependency)
        end
      end

      context "when the group's update-types accept the available update" do
        before do
          # The dependency is at 4.0.0, so this is a minor update the group will pick up itself.
          allow(stub_update_checker).to receive(:latest_version).and_return(Gem::Version.new("4.1.0"))
        end

        it "does not create an individual pull request" do
          expect(update_all_versions).not_to receive(:create_pull_request)
          update_all_versions.send(:check_and_create_pull_request, dependency)
        end
      end
    end
  end

  describe "#perform with a Cargo dependency locked at multiple versions" do
    include_context "with a Cargo dependency locked at multiple versions"

    let(:dependency_snapshot) { instance_double(Dependabot::DependencySnapshot, dependency_files: dependency_files) }

    before do
      allow(dependency_snapshot).to receive_messages(
        dependencies: [dependency], allowed_dependencies: [dependency], ungrouped_dependencies: [dependency]
      )
      allow(stub_update_checker).to receive(:up_to_date?).and_return(true)
    end

    it "passes per-version ignore ranges alongside the existing experiments" do
      perform
      expect(stub_update_checker_class).to have_received(:new).with(
        hash_including(options: job.experiments.merge(cargo_ignored_versions_by_locked_version: patch_ranges))
      )
    end

    context "when an explicit ignore applies equally to every locked version" do
      let(:update_rules) do
        { "ignore-conditions" => [{ "dependency-name" => "*", "version-requirement" => "= 3.0.10" }] }
      end

      it "passes the shared ignore without per-version options" do
        perform
        expect(stub_update_checker_class).to have_received(:new).with(
          hash_including(ignored_versions: ["= 3.0.10"], options: job.experiments)
        )
      end
    end

    context "when only major and minor updates are allowed" do
      let(:update_rules) do
        types = %w(version-update:semver-major version-update:semver-minor)
        { "allowed-updates" => [{ "dependency-name" => "*", "update-types" => types }] }
      end

      it "excludes patch updates relative to each locked version" do
        perform
        expect(stub_update_checker_class).to have_received(:new).with(
          hash_including(options: hash_including(cargo_ignored_versions_by_locked_version: patch_ranges))
        )
      end
    end
  end

  describe "#update_checker_for" do
    before do
      allow(job).to receive(:package_manager).and_return("bundler")
    end

    context "when job is a security update with cooldown configured" do
      let(:job_definition) do
        job_definition_fixture("bundler/version_updates/pull_request_simple").tap do |definition|
          definition["job"]["security_updates_only"] = true
          definition["job"]["dependencies"] = ["dummy-pkg-a"]
          definition["job"]["cooldown"] = {
            "default-days" => 7
          }
        end
      end

      it "does not pass cooldown to the UpdateChecker" do
        update_all_versions.send(:update_checker_for, dependency, raise_on_ignored: false)

        expect(stub_update_checker_class).to have_received(:new).with(
          hash_including(update_cooldown: nil)
        )
      end
    end

    context "when job is a version update without cooldown configured" do
      it "passes the default cooldown to the UpdateChecker" do
        update_all_versions.send(:update_checker_for, dependency, raise_on_ignored: false)

        expect(stub_update_checker_class).to have_received(:new).with(
          hash_including(
            update_cooldown: having_attributes(default_days: Dependabot::Job::DEFAULT_COOLDOWN_DAYS)
          )
        )
      end
    end

    context "when job is a version update with cooldown configured" do
      let(:job_definition) do
        job_definition_fixture("bundler/version_updates/pull_request_simple").tap do |definition|
          definition["job"]["security_updates_only"] = false
          definition["job"]["cooldown"] = {
            "default-days" => 7
          }
        end
      end

      it "passes cooldown to the UpdateChecker" do
        update_all_versions.send(:update_checker_for, dependency, raise_on_ignored: false)

        expect(stub_update_checker_class).to have_received(:new).with(
          hash_including(update_cooldown: having_attributes(default_days: 7))
        )
      end
    end

    context "when allow rules specify update-types (patch only)" do
      let(:job_definition) do
        job_definition_fixture("bundler/version_updates/allow_update_types_patch_only")
      end
      let(:dependency_files) do
        original_bundler_files(fixture: "bundler_allow_update_types")
      end

      it "passes ignored_versions that block major and minor updates to the UpdateChecker" do
        update_all_versions.send(:update_checker_for, dependency, raise_on_ignored: false)

        expect(stub_update_checker_class).to have_received(:new).with(
          hash_including(
            ignored_versions: a_collection_containing_exactly(
              a_string_matching(/>= 5/),
              a_string_matching(/>= 4\.1/)
            )
          )
        )
      end
    end

    context "when allow rules specify update-types (minor and patch)" do
      let(:job_definition) do
        job_definition_fixture("bundler/version_updates/allow_update_types_minor_and_patch")
      end
      let(:dependency_files) do
        original_bundler_files(fixture: "bundler_allow_update_types")
      end

      it "passes ignored_versions that block only major updates to the UpdateChecker" do
        update_all_versions.send(:update_checker_for, dependency, raise_on_ignored: false)

        expect(stub_update_checker_class).to have_received(:new).with(
          hash_including(
            ignored_versions: a_collection_containing_exactly(
              a_string_matching(/>= 5/)
            )
          )
        )
      end
    end

    context "when allow rules have no update-types" do
      let(:job_definition) do
        job_definition_fixture("bundler/version_updates/pull_request_simple")
      end

      it "passes no implicit ignored_versions to the UpdateChecker" do
        update_all_versions.send(:update_checker_for, dependency, raise_on_ignored: false)

        expect(stub_update_checker_class).to have_received(:new).with(
          hash_including(ignored_versions: [])
        )
      end
    end
  end

  describe "blocked versions ignored metric" do
    before do
      allow(job).to receive(:package_manager).and_return("bundler")
      allow(stub_update_checker).to receive_messages(up_to_date?: true)
      allow(update_all_versions).to receive(:all_versions_ignored?).and_return(false)
    end

    context "when the dependency has an active GitHub Security block" do
      before do
        allow(job).to receive(:blocked_versions_for?).with(dependency).and_return(true)
      end

      it "increments the ignored metric tagged with the package manager" do
        update_all_versions.send(:check_and_create_pull_request, dependency)

        expect(mock_service).to have_received(:increment_metric).with(
          "blocked_versions.ignored",
          tags: {
            operation: "version_update",
            package_manager: "bundler"
          }
        )
      end
    end

    context "when the dependency only has user ignore rules (no block)" do
      before do
        allow(job).to receive(:blocked_versions_for?).with(dependency).and_return(false)
      end

      it "does not increment the ignored metric" do
        update_all_versions.send(:check_and_create_pull_request, dependency)

        expect(mock_service).not_to have_received(:increment_metric).with(
          "blocked_versions.ignored",
          tags: anything
        )
      end
    end
  end
end
