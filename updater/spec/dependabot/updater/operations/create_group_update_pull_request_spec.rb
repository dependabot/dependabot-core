# typed: false
# frozen_string_literal: true

require "spec_helper"
require "support/dummy_pkg_helpers"
require "support/dependency_file_helpers"

require "dependabot/dependency_change"
require "dependabot/dependency_snapshot"
require "dependabot/service"
require "dependabot/updater/error_handler"
require "dependabot/updater/operations/create_group_update_pull_request"
require "dependabot/updater/group_dependency_selector"
require "dependabot/dependency_change_builder"
require "dependabot/notices"

require "dependabot/bundler"

RSpec.describe Dependabot::Updater::Operations::CreateGroupUpdatePullRequest do
  include DependencyFileHelpers
  include DummyPkgHelpers

  subject(:perform) { create_group_update_pull_request.perform }

  let(:create_group_update_pull_request) do
    described_class.new(
      service: mock_service,
      job: job,
      dependency_snapshot: dependency_snapshot,
      error_handler: mock_error_handler,
      group: dependency_group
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
      job:,
      fetched_files:
    )
  end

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

  let(:dependency_group) do
    instance_double(
      Dependabot::DependencyGroup,
      name: "dummy-group",
      dependencies: [dependency],
      rules: { "update-types" => ["all"] }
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
    class_double(Dependabot::Bundler::UpdateChecker, new: stub_update_checker)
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

  let(:stub_dependency_change) do
    instance_double(
      Dependabot::DependencyChange,
      updated_dependencies: [dependency],
      should_replace_existing_pr?: false,
      grouped_update?: false,
      matches_existing_pr?: false,
      notices: [warning_deprecation_notice]
    )
  end

  before do
    allow(Dependabot::UpdateCheckers).to receive(:for_package_manager).and_return(stub_update_checker_class)
    allow(Dependabot::DependencyChangeBuilder)
      .to receive(:create_from)
      .and_return(stub_dependency_change)
  end

  after do
    Dependabot::Experiments.reset!
  end

  describe "#perform" do
    let(:failed_dependency) do
      Dependabot::Dependency.new(
        name: "dummy-pkg-b",
        version: "1.0.0",
        requirements: [],
        package_manager: "bundler"
      )
    end

    let(:dependency_group) do
      instance_double(
        Dependabot::DependencyGroup,
        name: "dummy-group",
        dependencies: [dependency, failed_dependency]
      )
    end

    let(:dependency_change) do
      instance_double(Dependabot::DependencyChange, updated_dependencies: updated_dependencies)
    end

    before do
      allow(job).to receive_messages(
        dependencies: [dependency.name, failed_dependency.name],
        security_updates_only?: true
      )
      allow(create_group_update_pull_request).to receive(:dependency_change).and_return(dependency_change)
    end

    context "when the group has an updated dependency" do
      let(:updated_dependencies) { [dependency] }

      it "reports unhandled dependencies that failed to update" do
        expect(mock_error_handler).to receive(:handle_dependency_error)
          .with(
            error: an_object_having_attributes(
              class: Dependabot::DependabotError,
              message: "Security update failed for #{failed_dependency.name} #{failed_dependency.version}",
              backtrace: a_collection_including(a_kind_of(String))
            ),
            dependency: failed_dependency,
            dependency_group: dependency_group
          )

        perform
      end

      it "attaches the failure's context to the error report" do
        allow(job).to receive(:security_advisories).and_return(
          [
            Dependabot::Job::SecurityAdvisoryEntry.new(
              dependency_name: failed_dependency.name.upcase,
              affected_versions: ["< 2.0.0"],
              patched_versions: ["2.0.0"]
            )
          ]
        )
        reported_error = nil
        allow(mock_error_handler).to receive(:handle_dependency_error) { |error:, **| reported_error = error }

        perform

        expect(Dependabot::ErrorReportContext.build(error: reported_error)).to eq(
          "security-update-skip-reasons" => ["not-attempted"],
          "security-update-directories" => ["/"],
          "advisory-count" => 1,
          "advisory-has-patched-version" => true,
          "group-updated-dependency-count" => 1
        )
      end
    end

    context "when the group has no updated dependencies" do
      let(:updated_dependencies) { [] }

      before do
        allow(dependency_snapshot).to receive(:all_handled_dependencies).and_return(Set[dependency.name])
      end

      it "does not report dependencies handled under different casing" do
        allow(dependency_snapshot).to receive(:all_handled_dependencies)
          .and_return(Set[dependency.name.upcase, failed_dependency.name.upcase])
        expect(mock_error_handler).not_to receive(:handle_dependency_error)

        perform
      end

      it "reports unhandled dependencies that failed to update" do
        expect(mock_error_handler).to receive(:handle_dependency_error)
          .with(
            error: kind_of(Dependabot::DependabotError),
            dependency: failed_dependency,
            dependency_group: dependency_group
          )

        perform
      end
    end
  end

  describe "#perform with a coupled pip security fix" do
    let(:stub_update_checker_class) { class_double(Dependabot::UpdateCheckers::Base) }
    let(:dependency_group) { dependency_snapshot.groups.find { |group| group.name == "python" } }
    let(:dependency_files) do
      [Dependabot::DependencyFile.new(name: "constraints.txt", content: "pydantic==2.13.5\npydantic-core==2.46.5\n")]
    end
    let(:installed_dependencies) do
      [
        Dependabot::Dependency.new(name: "pydantic", version: "2.13.5", requirements: [], package_manager: "pip"),
        Dependabot::Dependency.new(name: "pydantic-core", version: "2.46.5", requirements: [], package_manager: "pip")
      ]
    end
    let(:dependency) { installed_dependencies.first }
    let(:lead_update) do
      Dependabot::Dependency.new(
        name: "pydantic",
        version: "2.14.4",
        previous_version: "2.13.5",
        requirements: [],
        previous_requirements: [],
        package_manager: "pip"
      )
    end
    let(:companion_update) do
      Dependabot::Dependency.new(
        name: "pydantic-core",
        version: "2.50.5",
        previous_version: "2.46.5",
        requirements: [],
        previous_requirements: [],
        package_manager: "pip",
        metadata: { coupled_pin_companion: true }
      )
    end
    let(:allowed_updates) { [{ "dependency-type" => "direct", "update-type" => "security" }] }
    let(:dependency_groups) do
      [{ "name" => "python", "applies-to" => "security-updates", "rules" => { "patterns" => ["*"] } }]
    end
    let(:job_definition) do
      base = super()
      base.fetch("job").merge!(
        "package-manager" => "pip",
        "dependencies" => ["pydantic"],
        "dependency-groups" => dependency_groups,
        "allowed-updates" => allowed_updates,
        "security-updates-only" => true,
        "security-advisories" => [{ "dependency-name" => "pydantic", "affected-versions" => ["<2.14.4"] }],
        "experiments" => {}
      )
      base
    end

    before do
      parser = instance_double(Dependabot::FileParsers::Base, parse: installed_dependencies, ecosystem: nil)
      parser_class = class_double(Dependabot::FileParsers::Base, new: parser)
      allow(Dependabot::FileParsers).to receive(:for_package_manager).with("pip").and_return(parser_class)
      allow(Dependabot::Utils).to receive(:version_class_for_package_manager)
        .with("pip").and_return(Dependabot::Bundler::Version)
      allow(Dependabot::Utils).to receive(:requirement_class_for_package_manager)
        .with("pip").and_return(Dependabot::Bundler::Requirement)
      allow(stub_update_checker_class).to receive(:new) do |options:, **|
        candidates = options.fetch(:coupled_pin_dependencies)
        allowed = candidates.include?(installed_dependencies.last)
        allow(stub_update_checker).to receive(:can_update?).with(requirements_to_unlock: :own).and_return(false)
        allow(stub_update_checker).to receive(:can_update?).with(requirements_to_unlock: :all).and_return(allowed)
        allow(stub_update_checker).to receive(:updated_dependencies)
          .with(requirements_to_unlock: :all)
          .and_return([lead_update, companion_update])
        stub_update_checker
      end
      allow(Dependabot::DependencyChangeBuilder).to receive(:create_from) do |updated_dependencies:, **|
        Dependabot::DependencyChange.new(
          job: job, updated_dependencies: updated_dependencies, updated_dependency_files: dependency_files
        )
      end
    end

    it "includes the required companion in the security pull request" do
      result = perform

      expect(mock_service).to have_received(:create_pull_request).with(result, "mock-sha")
      expect(result.updated_dependencies).to contain_exactly(lead_update, companion_update)
    end

    context "when the allow rules exclude the companion" do
      let(:allowed_updates) { [{ "dependency-name" => "pydantic", "update-type" => "security" }] }

      it "does not submit a partial update" do
        expect(perform.updated_dependencies).to be_empty
        expect(mock_service).not_to have_received(:create_pull_request)
        expect(Dependabot::DependencyChangeBuilder).not_to have_received(:create_from)
      end
    end

    context "when the allow rules exclude the lead" do
      let(:allowed_updates) { [{ "dependency-name" => "pydantic-core", "update-type" => "security" }] }

      it "does not write either pin" do
        expect(perform.updated_dependencies).to be_empty
        expect(mock_service).not_to have_received(:create_pull_request)
        expect(Dependabot::DependencyChangeBuilder).not_to have_received(:create_from)
      end
    end

    context "when the companion matches a more specific security group" do
      let(:dependency_groups) do
        super() + [{
          "name" => "core", "applies-to" => "security-updates", "rules" => { "patterns" => ["pydantic-core"] }
        }]
      end

      it "does not submit a partial update" do
        expect(perform.updated_dependencies).to be_empty
        expect(mock_service).not_to have_received(:create_pull_request)
      end
    end
  end

  describe "#perform with deferred security errors" do
    let(:dependency) do
      dependency_snapshot.all_dependencies.find { |candidate| candidate.name == "dummy-pkg-a" }
    end
    let(:dependency_group) do
      Dependabot::DependencyGroup.new(name: "security", rules: { "patterns" => ["*"] }).tap do |group|
        group.dependencies.push(dependency, successful_dependency)
      end
    end
    let(:successful_dependency) do
      dependency_snapshot.all_dependencies.find { |candidate| candidate.name == "dummy-git-dependency" }
    end
    let(:successful_update) do
      Dependabot::Dependency.new(
        name: successful_dependency.name,
        version: "2.0.0",
        previous_version: successful_dependency.version,
        requirements: successful_dependency.requirements,
        previous_requirements: successful_dependency.requirements,
        package_manager: "bundler"
      )
    end
    let(:stub_dependency_change) do
      Dependabot::DependencyChange.new(
        job: job,
        updated_dependencies: [successful_update],
        updated_dependency_files: dependency_files
      )
    end
    let(:successful_checker) do
      instance_double(
        Dependabot::UpdateCheckers::Base,
        dependency: successful_dependency,
        lowest_security_fix_version: "2.0.0",
        up_to_date?: false,
        requirements_unlocked_or_can_be?: true,
        can_update?: true,
        updated_dependencies: [successful_update]
      )
    end

    before do
      allow(job).to receive_messages(
        security_updates_only?: true,
        updating_a_pull_request?: false,
        dependencies: %w(dummy-pkg-a dummy-git-dependency),
        allowed_update?: true,
        security_advisories_for: [{}]
      )
      allow(stub_update_checker).to receive_messages(
        can_update?: false,
        lowest_resolvable_security_fix_version: nil
      )
      allow(stub_update_checker_class).to receive(:new) do |**arguments|
        arguments.fetch(:dependency).name == dependency.name ? stub_update_checker : successful_checker
      end
    end

    it "resolves the error details once and reports the captured payload" do
      expect(stub_update_checker).to receive(:conflicting_dependencies).once.and_return([])
      expect(mock_service).to receive(:record_update_job_error).with(
        error_type: "security_update_not_possible",
        error_details: {
          "dependency-name": dependency.name,
          "latest-resolvable-version": dependency.version,
          "lowest-non-vulnerable-version": "2.0.0",
          "conflicting-dependencies": []
        },
        dependency: nil
      )
      expect(mock_service).to receive(:create_pull_request)

      perform
    end

    context "when the group's update-types rules reject the dependency" do
      let(:dependency_group) do
        Dependabot::DependencyGroup.new(
          name: "security",
          rules: { "patterns" => ["*"], "update-types" => ["patch"] }
        ).tap { |group| group.dependencies.push(dependency) }
      end

      before do
        allow(stub_update_checker).to receive_messages(latest_version: "9.0.0", up_to_date?: false)
      end

      it "reports a diagnosed failure instead of deferring when no update is possible" do
        expect(mock_error_handler).not_to receive(:handle_dependency_error)
        expect(mock_service).to receive(:record_update_job_error)
          .with(hash_including(error_type: "security_update_not_possible"))

        perform
      end

      it "reports a concrete failure diagnosed in another directory once after all directories" do
        allow(job.source).to receive(:directories).and_return(%w(/ /))
        # The first directory can update (deferred); the second cannot (diagnosed).
        allow(stub_update_checker).to receive(:can_update?).and_return(true, false)
        expect(mock_error_handler).not_to receive(:handle_dependency_error)
        expect(mock_service).to receive(:record_update_job_error)
          .with(hash_including(error_type: "security_update_not_possible")).once

        perform
      end

      it "leaves it to an individual update instead of reporting an unknown error" do
        allow(stub_update_checker).to receive(:can_update?).and_return(true)
        expect(mock_error_handler).not_to receive(:handle_dependency_error)
        expect(mock_service).not_to receive(:record_update_job_error)
        expect(mock_service).not_to receive(:create_pull_request)

        perform
      end

      context "when the job's advisories do not cover the installed version" do
        before do
          allow(stub_update_checker).to receive(:vulnerable?).and_return(false)
        end

        it "reports that no security update is needed when no update is possible" do
          expect(mock_error_handler).not_to receive(:handle_dependency_error)
          expect(mock_service).to receive(:record_update_job_error)
            .with(error_type: "security_update_not_needed", error_details: { "dependency-name": dependency.name })

          perform
        end

        it "keeps the unknown error when the job has no advisory for the dependency" do
          # Without an advisory the job cannot tell whether the version is affected, so "not needed" would hide it.
          allow(job).to receive(:security_advisories_for).and_return([])
          expect(mock_error_handler).to receive(:handle_dependency_error)
            .with(error: kind_of(Dependabot::DependabotError), dependency: dependency, dependency_group: anything)
          expect(mock_service).not_to receive(:record_update_job_error)

          perform
        end

        it "reports why the update failed with the unknown error" do
          allow(job).to receive(:security_advisories_for).and_return([])
          reported_error = nil
          allow(mock_error_handler).to receive(:handle_dependency_error) { |error:, **| reported_error = error }

          perform

          expect(Dependabot::ErrorReportContext.build(error: reported_error)).to include(
            "security-update-skip-reasons" => ["/: update-types-rejected"],
            "security-update-directories" => ["/"],
            "advisory-count" => 0,
            "advisory-has-patched-version" => false,
            "lowest-security-fix-version" => "2.0.0",
            "group-updated-dependency-count" => 0
          )
        end

        context "when the installed version is a git SHA" do
          let(:dependency) do
            dependency_snapshot.all_dependencies.find { |candidate| candidate.name == "dummy-git-dependency" }
          end

          it "keeps the unknown error, since the version cannot be checked against the advisories" do
            expect(dependency.version).to eq("20151f9b67c8a04461fa0ee28385b6187b86587b")
            expect(mock_error_handler).to receive(:handle_dependency_error)
              .with(error: kind_of(Dependabot::DependabotError), dependency: dependency, dependency_group: anything)
            expect(mock_service).not_to receive(:record_update_job_error)

            perform
          end
        end

        it "reports that no security update is needed when the dependency is up to date" do
          allow(stub_update_checker).to receive(:up_to_date?).and_return(true)
          expect(mock_error_handler).not_to receive(:handle_dependency_error)
          expect(mock_service).to receive(:record_update_job_error)
            .with(error_type: "security_update_not_needed", error_details: { "dependency-name": dependency.name })

          perform
        end
      end
    end

    it "reports that no security update is needed when all versions are ignored and none is vulnerable" do
      allow(stub_update_checker).to receive(:vulnerable?).and_return(false)
      allow(stub_update_checker).to receive(:lowest_security_fix_version).and_raise(Dependabot::AllVersionsIgnored)
      expect(mock_error_handler).not_to receive(:handle_dependency_error)
      expect(mock_service).to receive(:record_update_job_error)
        .with(error_type: "security_update_not_needed", error_details: { "dependency-name": dependency.name })
      expect(mock_service).to receive(:create_pull_request)

      perform
    end

    it "still creates a PR when resolving another dependency's error details fails" do
      resolver_error = RuntimeError.new("resolver failed")
      allow(stub_update_checker).to receive(:lowest_resolvable_security_fix_version).and_raise(resolver_error)
      expect(mock_error_handler).to receive(:handle_dependency_error)
        .with(error: resolver_error, dependency: dependency, dependency_group: dependency_group)
      expect(mock_service).to receive(:create_pull_request) do |change, _base_commit|
        expect(change.updated_dependencies.map(&:name)).to eq([successful_dependency.name])
      end

      expect { perform }.not_to raise_error
    end
  end

  describe "#dependency_change" do
    before do
      allow(dependency).to receive(:all_versions).and_return(["4.0.0", "4.1.0", "4.2.0"])
      allow(job).to receive(:package_manager).and_return("bundler")
    end

    context "when the update is allowed" do
      before do
        allow(job).to receive(:allowed_update?).and_return(true)
      end

      context "when pull request does not already exist" do
        it "creates a pull request with deprecation notice" do
          expect(create_group_update_pull_request).to receive(:perform)
          expect(stub_dependency_change.notices)
            .to include(warning_deprecation_notice)

          create_group_update_pull_request.perform
        end
      end

      context "when GroupDependencySelector filtering is enabled" do
        let(:dependency_b) do
          Dependabot::Dependency.new(
            name: "dummy-pkg-b",
            version: "1.0.0",
            requirements: [{
              file: "Gemfile",
              requirement: "~> 1.0.0",
              groups: ["default"],
              source: nil
            }],
            package_manager: "bundler",
            metadata: { all_versions: ["1.0.0"] }
          )
        end

        let(:dependency_group) do
          Dependabot::DependencyGroup.new(
            name: "dummy-group",
            rules: { "patterns" => ["dummy-pkg-a"] }
          )
        end

        let(:stub_dependency_change_with_multiple_deps) do
          Dependabot::DependencyChange.new(
            job: job,
            updated_dependencies: [dependency, dependency_b],
            updated_dependency_files: []
          )
        end

        before do
          # Mock the job to allow all updates for simplicity
          allow(job).to receive(:allowed_update?).and_return(true)
        end

        it "filters out dependencies not in the group" do
          # Override the dependency change builder to return our test change
          allow(create_group_update_pull_request).to receive(:compile_all_dependency_changes_for)
            .with(dependency_group)
            .and_return(stub_dependency_change_with_multiple_deps)

          result = create_group_update_pull_request.send(:dependency_change)

          # Only dummy-pkg-a should remain after filtering (dummy-pkg-b should be filtered out)
          expect(result.updated_dependencies.map(&:name)).to eq(["dummy-pkg-a"])
        end

        it "handles empty dependency changes gracefully" do
          empty_change = Dependabot::DependencyChange.new(
            job: job,
            updated_dependencies: [],
            updated_dependency_files: []
          )

          allow(create_group_update_pull_request).to receive(:compile_all_dependency_changes_for)
            .with(dependency_group)
            .and_return(empty_change)

          result = create_group_update_pull_request.send(:dependency_change)

          expect(result.updated_dependencies).to be_empty
        end

        it "preserves dependency files during filtering" do
          dependency_file = instance_double(
            Dependabot::DependencyFile,
            name: "Gemfile.lock",
            directory: "."
          )
          change_with_files = Dependabot::DependencyChange.new(
            job: job,
            updated_dependencies: [dependency, dependency_b],
            updated_dependency_files: [dependency_file]
          )

          allow(create_group_update_pull_request).to receive(:compile_all_dependency_changes_for)
            .with(dependency_group)
            .and_return(change_with_files)

          result = create_group_update_pull_request.send(:dependency_change)

          # Files should be preserved even after dependency filtering
          expect(result.updated_dependency_files).to eq([dependency_file])
        end
      end
    end
  end
end
