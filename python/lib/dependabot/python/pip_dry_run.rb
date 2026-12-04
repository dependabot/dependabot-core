# typed: strict
# frozen_string_literal: true

require "json"
require "shellwords"
require "sorbet-runtime"

require "dependabot/credential"
require "dependabot/dependency_file"
require "dependabot/errors"
require "dependabot/shared_helpers"
require "dependabot/python/authed_url_builder"
require "dependabot/python/requirements_file_parser"

module Dependabot
  module Python
    # Runs `pip install --dry-run --report` for a requirements root and reads pip's installation report.
    class PipDryRun
      extend T::Sig

      REPORT_FILENAME = "dependabot-pip-report.json"
      SUPPORTED_REPORT_VERSION = "1"
      # The shell helper's timeout only fires on inactivity, so a slow resolve that keeps printing could run forever.
      TIMEOUT_SECONDS = 300
      FINGERPRINT =
        "timeout -k <grace> <seconds> pyenv exec pip install --dry-run --ignore-installed " \
        "--report <report> -r <requirements_file>"

      class InvalidPipReport < Dependabot::DependabotError; end
      class TimedOut < SharedHelpers::HelperSubprocessFailed; end

      TIMED_OUT_EXIT_STATUS = /\bexit 124\z/

      sig do
        params(
          dependency_files: T::Array[Dependabot::DependencyFile],
          credentials: T::Array[Dependabot::Credential]
        ).void
      end
      def initialize(dependency_files:, credentials:)
        @dependency_files = dependency_files
        @credentials = credentials
      end

      # Must run in a directory holding the dependency files. Returns the report's `install` entries.
      sig { params(root: String).returns(T::Array[Object]) }
      def run(root)
        SharedHelpers.run_shell_command(
          command(root),
          allow_unsafe_shell_command: true,
          env: environment,
          fingerprint: FINGERPRINT,
          stderr_to_stdout: true
        )
        read_report
      rescue SharedHelpers::HelperSubprocessFailed => e
        raise unless e.error_context[:process_exit_value].to_s.match?(TIMED_OUT_EXIT_STATUS)

        raise TimedOut.new(message: "pip timed out after #{TIMEOUT_SECONDS} seconds", error_context: e.error_context)
      end

      # A requirements-file index option replaces the index pip is given through the environment, and a
      # `pip.conf` extra index would be queried without the job's credentials.
      sig { params(component: RequirementsFileParser::Component).returns(T::Boolean) }
      def index_configuration_supported?(component)
        return false if component.has_index_options && python_index_credentials?

        !pip_config_extra_indexes_override_credentials?
      end

      private

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      attr_reader :dependency_files

      sig { returns(T::Array[Dependabot::Credential]) }
      attr_reader :credentials

      sig { params(root: String).returns(String) }
      def command(root)
        command = [
          "timeout", "-k", "5", TIMEOUT_SECONDS.to_s,
          "pyenv", "exec", "pip", "install", "--dry-run", "--ignore-installed",
          "--report", REPORT_FILENAME
        ]
        Shellwords.join([*command, "-r", root])
      end

      sig { returns(T::Hash[String, String]) }
      def environment
        environment = T.let({}, T::Hash[String, String])

        base_credential = index_credentials.find(&:replaces_base?)
        environment["PIP_INDEX_URL"] = AuthedUrlBuilder.authed_url(credential: base_credential) if base_credential

        extra_index_urls = index_credentials.reject(&:replaces_base?).map do |credential|
          AuthedUrlBuilder.authed_url(credential: credential)
        end
        environment["PIP_EXTRA_INDEX_URL"] = extra_index_urls.join(" ") if extra_index_urls.any?
        environment["PIP_CONFIG_FILE"] = File.expand_path("pip.conf") if pip_config

        environment
      end

      sig { returns(T::Array[Object]) }
      def read_report
        report = T.let(JSON.parse(File.read(REPORT_FILENAME)), Object)
        raise InvalidPipReport, "pip report must be an object" unless report.is_a?(Hash)

        version = T.let(report["version"], Object)
        unless version == SUPPORTED_REPORT_VERSION
          raise InvalidPipReport, "unsupported pip report version: #{version.inspect}"
        end

        installs = T.let(report["install"], Object)
        raise InvalidPipReport, "pip report install must be an array" unless installs.is_a?(Array)

        installs.map { |entry| T.let(entry, Object) }
      rescue JSON::ParserError, Errno::ENOENT => e
        raise InvalidPipReport, "invalid pip report: #{e.message}"
      end

      sig { returns(T::Array[Dependabot::Credential]) }
      def index_credentials
        credentials.select { |credential| credential["type"] == "python_index" }
      end

      sig { returns(T::Boolean) }
      def python_index_credentials?
        index_credentials.any?
      end

      sig { returns(T::Boolean) }
      def pip_config_extra_indexes_override_credentials?
        return false unless index_credentials.any? { |credential| !credential.replaces_base? }

        pip_config&.content&.match?(/^\s*extra-index-url\s*=/i) == true
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def pip_config
        dependency_files.find { |file| file.name == "pip.conf" }
      end
    end
  end
end
