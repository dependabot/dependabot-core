# typed: false
# frozen_string_literal: true

require "spec_helper"
require "dependabot/update_files_command"
require "dependabot/bundler"
require "tmpdir"

RSpec.describe Dependabot::UpdateFilesCommand do
  subject(:job) { described_class.new(fetched_files) }

  let(:service) do
    instance_double(
      Dependabot::Service,
      capture_exception: nil,
      mark_job_as_processed: nil,
      record_update_job_error: nil,
      record_update_job_unknown_error: nil,
      update_dependency_list: nil,
      increment_metric: nil,
      wait_for_calls_to_finish: nil
    )
  end
  let(:job_definition) do
    JSON.parse(fixture("jobs/job_without_credentials.json"))
  end
  let(:manifest) do
    Dependabot::DependencyFile.new(
      name: "Gemfile",
      content: fixture("bundler/original/Gemfile"),
      directory: "/"
    )
  end
  let(:fetched_files) do
    # We no longer write encoded files to disk, need to migrate the fixtures in this test
    Dependabot::FetchedFiles.new(
      dependency_files: [manifest],
      base_commit_sha: "1c6331732c41e4557a16dacb82534f1d1c831848"
    )
  end
  let(:job_id) { "123123" }
  let(:parsed_job_definition) do
    Dependabot::Job.parse_input(job_id: job_id, job_definition: job_definition, repo_contents_path: nil)
  end

  before do
    allow(Dependabot::Service).to receive(:new).and_return(service)
    allow(Dependabot::Environment).to receive_messages(
      job_id: job_id,
      job_token: "mock_token",
      repo_contents_path: nil
    )
    allow(Dependabot::Environment).to receive(:job_definition) { parsed_job_definition }
  end

  describe "#perform_job" do
    subject(:perform_job) { job.perform_job }

    context "with an invalid command" do
      before { job_definition["job"]["command"] = "invalid" }

      it "reports the error and marks the job as processed" do
        expect(service).to receive(:capture_exception).with(error: an_instance_of(KeyError), job: nil)
        expect(service).to receive(:record_update_job_error).with(
          error_type: "update_files_error",
          error_details: hash_including(Dependabot::ErrorAttributes::JOB_ID => job_id)
        )
        expect(service).to receive(:mark_job_as_processed).with(fetched_files.base_commit_sha)
        expect { perform_job }.not_to raise_error
      end
    end

    it "delegates to Dependabot::Updater" do
      dummy_runner = double(run: nil)
      base_commit_sha = "1c6331732c41e4557a16dacb82534f1d1c831848"
      allow(Dependabot::Updater)
        .to receive(:new)
        .with(
          service: service,
          job: an_object_having_attributes(id: job_id, repo_contents_path: nil),
          dependency_snapshot: an_object_having_attributes(base_commit_sha: base_commit_sha)
        )
        .and_return(dummy_runner)
      expect(dummy_runner).to receive(:run)
      expect(service).to receive(:mark_job_as_processed)
        .with(base_commit_sha)
      expect(service).to receive(:update_dependency_list)
        .with(dependency_snapshot: an_instance_of(Dependabot::DependencySnapshot))

      perform_job

      expect(Dependabot::Updater)
        .to have_received(:new)
        .with(
          service: service,
          job: an_object_having_attributes(id: job_id, repo_contents_path: nil),
          dependency_snapshot: an_object_having_attributes(base_commit_sha: base_commit_sha)
        )
    end
  end

  describe "#perform_job when there is an error parsing the dependency files" do
    subject(:perform_job) { job.perform_job }

    before do
      allow(Dependabot.logger).to receive(:info)
      allow(Dependabot.logger).to receive(:error)
      allow(Sentry).to receive(:capture_exception)
      allow(Dependabot::DependencySnapshot).to receive(:create_from_job_definition).and_raise(error)
    end

    shared_examples "a fast-failed job" do
      it "marks the job as processed without proceeding further" do
        expect(service).to receive(:mark_job_as_processed)
        expect(Dependabot::Updater).not_to receive(:new)

        perform_job
      end
    end

    context "when there is an unsupported package manager version" do
      let(:error) do
        Dependabot::ToolVersionNotSupported.new(
          "bundler",       # tool name
          "1.0.0",         # detected version
          ">= 2.0.0"       # supported versions
        )
      end

      it_behaves_like "a fast-failed job"

      it "records the unsupported version error with details" do
        expect(service).to receive(:record_update_job_error).with(
          error_type: "tool_version_not_supported",
          error_details: {
            "tool-name": "bundler",
            "detected-version": "1.0.0",
            "supported-versions": ">= 2.0.0"
          }
        )
        expect(service).to receive(:mark_job_as_processed)

        perform_job
      end
    end

    context "with an update files error (cloud)" do
      let(:error) { StandardError.new("hell") }

      before do
        Dependabot::Experiments.register(:record_update_job_unknown_error, true)
      end

      after do
        Dependabot::Experiments.reset!
      end

      it_behaves_like "a fast-failed job"

      it "captures the exception and records to a update job error api" do
        expect(service).to receive(:capture_exception)
        expect(service).to receive(:record_update_job_error).with(
          error_type: "update_files_error",
          error_details: {
            Dependabot::ErrorAttributes::BACKTRACE => an_instance_of(String),
            Dependabot::ErrorAttributes::MESSAGE => "hell",
            Dependabot::ErrorAttributes::CLASS => "StandardError",
            Dependabot::ErrorAttributes::PACKAGE_MANAGER => "bundler",
            Dependabot::ErrorAttributes::JOB_ID => "123123",
            Dependabot::ErrorAttributes::DEPENDENCY_GROUPS => []
          }
        )

        perform_job
      end

      it "captures the exception and records the a update job unknown error api" do
        expect(service).to receive(:capture_exception)
        expect(service).to receive(:record_update_job_unknown_error).with(
          error_type: "update_files_error",
          error_details: {
            Dependabot::ErrorAttributes::BACKTRACE => an_instance_of(String),
            Dependabot::ErrorAttributes::MESSAGE => "hell",
            Dependabot::ErrorAttributes::CLASS => "StandardError",
            Dependabot::ErrorAttributes::PACKAGE_MANAGER => "bundler",
            Dependabot::ErrorAttributes::JOB_ID => "123123",
            Dependabot::ErrorAttributes::DEPENDENCY_GROUPS => []
          }
        )

        perform_job
        Dependabot::Experiments.reset!
      end

      context "with an EOF socket error" do
        let(:error) do
          Excon::Error::Socket.new(EOFError.new).tap do |socket_error|
            socket_error.set_backtrace(
              [
                "/home/dependabot/common/lib/dependabot/registry_client.rb:32:in 'get'",
                "/home/dependabot/bundler/lib/dependabot/bundler/file_parser.rb:100:in 'parse'"
              ]
            )
          end
        end

        it "records the duplicate unknown error without a fingerprint" do
          expect(service).to receive(:record_update_job_unknown_error).with(
            error_type: "update_files_error",
            error_details: hash_excluding(
              Dependabot::ErrorAttributes::FINGERPRINT
            )
          )

          perform_job
        end
      end
    end

    context "with an update files error (ghes)" do
      let(:error) { StandardError.new("hell") }

      it_behaves_like "a fast-failed job"

      it "captures the exception and records to a update job error api" do
        expect(service).to receive(:capture_exception)
        expect(service).to receive(:record_update_job_error).with(
          error_type: "update_files_error",
          error_details: {
            Dependabot::ErrorAttributes::BACKTRACE => an_instance_of(String),
            Dependabot::ErrorAttributes::MESSAGE => "hell",
            Dependabot::ErrorAttributes::CLASS => "StandardError",
            Dependabot::ErrorAttributes::PACKAGE_MANAGER => "bundler",
            Dependabot::ErrorAttributes::JOB_ID => "123123",
            Dependabot::ErrorAttributes::DEPENDENCY_GROUPS => []
          }
        )

        perform_job
      end

      it "captures the exception and does not records the update job unknown error api" do
        expect(service).to receive(:capture_exception)
        expect(service).not_to receive(:record_update_job_unknown_error)

        perform_job
        Dependabot::Experiments.reset!
      end
    end

    context "with a Dependabot::RepoNotFound error" do
      let(:error) { Dependabot::RepoNotFound.new("dependabot/four-oh-four") }

      it_behaves_like "a fast-failed job"

      it "does not capture the exception or record a job error" do
        expect(service).not_to receive(:capture_exception)
        expect(service).not_to receive(:record_update_job_error)

        perform_job
      end
    end

    context "with a Dependabot::DependencyFileNotEvaluatable error" do
      let(:error) { Dependabot::DependencyFileNotEvaluatable.new("message") }

      it_behaves_like "a fast-failed job"

      it "only records a job error" do
        expect(service).not_to receive(:capture_exception)
        expect(service).to receive(:record_update_job_error).with(
          error_type: "dependency_file_not_evaluatable",
          error_details: { message: "message" }
        )

        perform_job
      end
    end

    context "with a Dependabot::DependencyFileNotResolvable error" do
      let(:error) { Dependabot::DependencyFileNotResolvable.new("message") }

      it_behaves_like "a fast-failed job"

      it "only records a job error" do
        expect(service).not_to receive(:capture_exception)
        expect(service).to receive(:record_update_job_error).with(
          error_type: "dependency_file_not_resolvable",
          error_details: { message: "message" }
        )

        perform_job
      end
    end

    context "with a Dependabot::BranchNotFound error" do
      let(:error) { Dependabot::BranchNotFound.new("my_branch") }

      it_behaves_like "a fast-failed job"

      it "only records a job error" do
        expect(service).not_to receive(:capture_exception)
        expect(service).to receive(:record_update_job_error).with(
          error_type: "branch_not_found",
          error_details: {
            "branch-name": "my_branch",
            message: anything # The original tests don't specify custom messages
          }
        )

        perform_job
      end
    end

    context "with a Dependabot::DependencyFileNotParseable error" do
      let(:error) { Dependabot::DependencyFileNotParseable.new("path/to/file", "a") }

      it_behaves_like "a fast-failed job"

      it "only records a job error" do
        expect(service).not_to receive(:capture_exception)
        expect(service).to receive(:record_update_job_error).with(
          error_type: "dependency_file_not_parseable",
          error_details: { "file-path": "path/to/file", message: "a" }
        )

        perform_job
      end
    end

    context "with a Dependabot::DependencyFileNotParseable error" do
      let(:error) { Dependabot::DependencyFileNotParseable.new("path/to/file", "a") }

      let(:snapshot) do
        instance_double(
          Dependabot::DependencySnapshot,
          base_commit_sha: "1c6331732c41e4557a16dacb82534f1d1c831848"
        )
      end

      let(:updater) do
        instance_double(
          Dependabot::Updater,
          service: service,
          job: job,
          dependency_snapshot: snapshot
        )
      end

      before do
        allow(Dependabot::DependencySnapshot).to receive(:create_from_job_definition).and_return(snapshot)
        allow(Dependabot::Updater).to receive(:new).and_return(updater)
        allow(updater).to receive(:run).and_raise(error)
      end

      it "only records a job error" do
        expect(service).not_to receive(:capture_exception)
        expect(service).to receive(:record_update_job_error).with(
          error_type: "dependency_file_not_parseable",
          error_details: { "file-path": "path/to/file", message: "a" }
        )

        perform_job
      end
    end

    context "with a Dependabot::DependencyFileNotFound error" do
      let(:error) { Dependabot::DependencyFileNotFound.new("path/to/file") }

      it_behaves_like "a fast-failed job"

      it "only records a job error" do
        expect(service).not_to receive(:capture_exception)
        expect(service).to receive(:record_update_job_error).with(
          error_type: "dependency_file_not_found",
          error_details: {
            message: "path/to/file not found",
            "file-path": "path/to/file"
          }
        )

        perform_job
      end
    end

    context "with a Dependabot::PathDependenciesNotReachable error" do
      let(:error) { Dependabot::PathDependenciesNotReachable.new(["bad_gem"]) }

      it_behaves_like "a fast-failed job"

      it "only records a job error" do
        expect(service).not_to receive(:capture_exception)
        expect(service).to receive(:record_update_job_error).with(
          error_type: "path_dependencies_not_reachable",
          error_details: { dependencies: ["bad_gem"] }
        )

        perform_job
      end
    end

    context "with a Dependabot::PrivateSourceAuthenticationFailure error" do
      let(:error) { Dependabot::PrivateSourceAuthenticationFailure.new("some.example.com") }

      it_behaves_like "a fast-failed job"

      it "only records a job error" do
        expect(service).not_to receive(:capture_exception)
        expect(service).to receive(:record_update_job_error).with(
          error_type: "private_source_authentication_failure",
          error_details: { source: "some.example.com" }
        )

        perform_job
      end
    end

    context "with a Dependabot::GitDependenciesNotReachable error" do
      let(:error) { Dependabot::GitDependenciesNotReachable.new("https://example.com") }

      it_behaves_like "a fast-failed job"

      it "only records a job error" do
        expect(service).not_to receive(:capture_exception)
        expect(service).to receive(:record_update_job_error).with(
          error_type: "git_dependencies_not_reachable",
          error_details: { "dependency-urls": ["https://example.com"] }
        )

        perform_job
      end
    end

    context "with a Dependabot::NotImplemented error" do
      let(:error) { Dependabot::NotImplemented.new("foo") }

      it_behaves_like "a fast-failed job"

      it "only records a job error" do
        expect(service).not_to receive(:capture_exception)
        expect(service).to receive(:record_update_job_error).with(
          error_type: "not_implemented",
          error_details: { message: "foo" }
        )

        perform_job
      end
    end

    context "with Octokit::ServerError" do
      let(:error) { Octokit::ServerError.new }

      it_behaves_like "a fast-failed job"

      it "only records a job error" do
        expect(service).not_to receive(:capture_exception)
        expect(service).to receive(:record_update_job_error).with(
          error_type: "server_error",
          error_details: nil
        )

        perform_job
      end
    end

    Dependabot::Updater::ErrorHandler::RUN_HALTING_ERRORS.each do |error_class, error_type|
      context "with #{error_class}" do
        let(:error) do
          if error_class == Octokit::Unauthorized
            Octokit::Unauthorized.new
          else
            error_class.new("message")
          end
        end

        it_behaves_like "a fast-failed job"

        it "only records a job error" do
          expect(service).not_to receive(:capture_exception)
          expect(service).to receive(:record_update_job_error).with(
            error_type: error_type,
            error_details: nil
          )

          perform_job
        end
      end
    end
  end

  describe "#perform_job with blocked versions experiment enabled" do
    subject(:perform_job) { job.perform_job }

    before do
      Dependabot::Experiments.register(:blocked_versions, true)
      allow(service).to receive(:fetch_blocked_versions).and_return(blocked_versions)
    end

    after do
      Dependabot::Experiments.reset!
    end

    let(:blocked_versions) do
      [
        { "dependency-name" => "rails", "version-requirement" => "= 7.0.0", "reason" => "vulnerability" }
      ]
    end

    it "fetches blocked versions and sets them on the job" do
      dummy_runner = double(run: nil)
      allow(Dependabot::Updater).to receive(:new).and_return(dummy_runner)
      allow(dummy_runner).to receive(:run)
      allow(service).to receive(:mark_job_as_processed)
      allow(service).to receive(:update_dependency_list)

      expect(service).to receive(:fetch_blocked_versions).with("bundler")

      perform_job

      job_instance = job.send(:job)
      expect(job_instance.blocked_versions).to contain_exactly(
        an_object_having_attributes(
          dependency_name: "rails",
          version_requirement: "= 7.0.0",
          reason: "vulnerability"
        )
      )
    end

    context "when the experiment is enabled via the job definition" do
      let(:job_definition) do
        definition = JSON.parse(fixture("jobs/job_without_credentials.json"))
        definition["job"]["experiments"] = { "blocked-versions" => true }
        definition
      end

      before do
        Dependabot::Experiments.reset!
        allow(service).to receive(:fetch_blocked_versions).and_return(blocked_versions)
      end

      it "registers the experiment from the job payload and fetches blocked versions" do
        dummy_runner = double(run: nil)
        allow(Dependabot::Updater).to receive(:new).and_return(dummy_runner)
        allow(dummy_runner).to receive(:run)
        allow(service).to receive(:mark_job_as_processed)
        allow(service).to receive(:update_dependency_list)

        expect(service).to receive(:fetch_blocked_versions).with("bundler")

        perform_job

        job_instance = job.send(:job)
        expect(job_instance.blocked_versions).to contain_exactly(
          an_object_having_attributes(
            dependency_name: "rails",
            version_requirement: "= 7.0.0",
            reason: "vulnerability"
          )
        )
      end
    end

    context "when the experiment is not enabled" do
      before do
        Dependabot::Experiments.reset!
      end

      it "does not fetch blocked versions" do
        dummy_runner = double(run: nil)
        allow(Dependabot::Updater).to receive(:new).and_return(dummy_runner)
        allow(dummy_runner).to receive(:run)
        allow(service).to receive(:mark_job_as_processed)
        allow(service).to receive(:update_dependency_list)

        expect(service).not_to receive(:fetch_blocked_versions)

        perform_job

        job_instance = job.send(:job)
        expect(job_instance.blocked_versions).to eq([])
      end
    end

    context "when the API returns no blocked versions" do
      let(:blocked_versions) { [] }

      it "assigns empty blocked versions to the job" do
        dummy_runner = double(run: nil)
        allow(Dependabot::Updater).to receive(:new).and_return(dummy_runner)
        allow(dummy_runner).to receive(:run)
        allow(service).to receive(:mark_job_as_processed)
        allow(service).to receive(:update_dependency_list)

        perform_job

        job_instance = job.send(:job)
        expect(job_instance.blocked_versions).to eq([])
      end
    end

    context "when the API returns no blocked versions but the job definition provides some" do
      let(:blocked_versions) { [] }
      let(:job_definition) do
        definition = JSON.parse(fixture("jobs/job_without_credentials.json"))
        definition["job"]["blocked-versions"] = [
          { "dependency-name" => "minimist", "version-requirement" => "1.2.8", "reason" => "malware" }
        ]
        definition
      end

      it "honours the blocked versions from the job definition" do
        dummy_runner = instance_double(Dependabot::Updater, run: nil)
        allow(Dependabot::Updater).to receive(:new).and_return(dummy_runner)
        allow(dummy_runner).to receive(:run)
        allow(service).to receive(:mark_job_as_processed)
        allow(service).to receive(:update_dependency_list)

        perform_job

        job_instance = job.send(:job)
        expect(job_instance.blocked_versions).to contain_exactly(
          an_object_having_attributes(
            dependency_name: "minimist",
            version_requirement: "1.2.8",
            reason: "malware"
          )
        )
      end
    end
  end
end
