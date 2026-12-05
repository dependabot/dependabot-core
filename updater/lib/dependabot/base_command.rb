# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/api_client"
require "dependabot/error_report_context"
require "dependabot/errors"
require "dependabot/service"
require "dependabot/logger"
require "dependabot/logger/formats"
require "dependabot/environment"

module Dependabot
  class RunFailure < StandardError; end

  class BaseCommand
    extend T::Sig
    extend T::Helpers

    abstract!

    # Implement in subclass
    sig { abstract.void }
    def perform_job; end

    # Implement in subclass
    sig { abstract.returns(Dependabot::Job) }
    def job; end

    # Implement in subclass
    sig { abstract.returns(T.nilable(String)) }
    def base_commit_sha; end

    # TODO: Avoid rescuing StandardError at this point in the code
    #
    # This means that exceptions in tests can occasionally be swallowed
    # and we must rely on reading RSpec output to detect certain problems.
    sig { void }
    def run
      Dependabot.logger.formatter = Dependabot::Logger::JobFormatter.new(job_id)
      Dependabot.logger.info("Starting job processing")
      perform_job
      Dependabot.logger.info("Finished job processing")
    rescue StandardError => e
      handle_exception(e)
      service.mark_job_as_processed(base_commit_sha)
    ensure
      # Ensure that we shut down the open telemetry exporter.
      ::Dependabot::OpenTelemetry.shutdown
      Dependabot.logger.formatter = Dependabot::Logger::BasicFormatter.new
      # Append summary to logs
      Dependabot.logger.info(service.summary) unless service.noop?
      # Write a summary.md file if we are running in Actions
      service.write_workflow_summary(
        command: constructed_job&.command || "",
        package_manager: constructed_job&.package_manager || ""
      )
      raise Dependabot::RunFailure if Dependabot::Environment.github_actions? && service.failure?
    end

    sig { params(err: StandardError).void }
    def handle_exception(err)
      Dependabot.logger.error(err.message)
      err.backtrace&.each { |line| Dependabot.logger.error(line) }
      service.capture_exception(error: err, job: constructed_job)
      service.record_update_job_error(error_type: "unknown_error", error_details: { message: err.message })
      # We don't set this flag in GHES because there older GHES version does not support reporting unknown errors.
      handle_unknown_error(err) if Experiments.enabled?(:record_update_job_unknown_error)
    end

    sig { params(err: StandardError).void }
    def handle_unknown_error(err)
      fingerprint = (if err.respond_to?(:sentry_context)
                       T.cast(
                         err,
                         Dependabot::HasSentryContext
                       ).sentry_context[:fingerprint]
                     end)

      error_details = {
        ErrorAttributes::CLASS => err.class.to_s,
        ErrorAttributes::MESSAGE => err.message,
        ErrorAttributes::BACKTRACE => err.backtrace&.join("\n"),
        ErrorAttributes::FINGERPRINT => fingerprint,
        ErrorAttributes::CONTEXT => ErrorReportContext.build(error: err)
      }.compact.merge(job_error_context)
      service.record_update_job_unknown_error(error_type: "updater_error", error_details: error_details)
      service.increment_metric(
        "updater.update_job_unknown_error",
        tags: {
          package_manager: constructed_job&.package_manager || "unknown",
          class_name: err.class.name
        }
      )
    end

    sig { returns(T.nilable(Dependabot::Job)) }
    def constructed_job
      @job = T.let(@job, T.nilable(Dependabot::Job))
    end

    sig { returns(T::Hash[String, Object]) }
    def job_error_context
      current_job = constructed_job
      {
        ErrorAttributes::PACKAGE_MANAGER => current_job&.package_manager,
        ErrorAttributes::JOB_ID => job_id,
        ErrorAttributes::DEPENDENCIES => current_job&.dependencies,
        ErrorAttributes::DEPENDENCY_GROUPS => current_job&.dependency_groups&.map(&:to_h)
      }.compact
    end

    sig { returns(String) }
    def job_id
      Environment.job_id
    end

    sig { returns(Dependabot::ApiClient) }
    def api_client
      @api_client ||= T.let(
        Dependabot::ApiClient.new(
          Environment.api_url,
          job_id,
          Environment.job_token
        ),
        T.nilable(Dependabot::ApiClient)
      )
    end

    sig { returns(Dependabot::Service) }
    def service
      @service ||= T.let(
        Dependabot::Service.new(client: api_client),
        T.nilable(Dependabot::Service)
      )
    end
  end
end
