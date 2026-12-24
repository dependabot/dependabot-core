# typed: strong
# frozen_string_literal: true

require "digest"
require "English"
require "excon"
require "fileutils"
require "json"
require "open3"
require "sorbet-runtime"
require "tmpdir"
require "securerandom"

require "dependabot/credential"
require "dependabot/simple_instrumentor"
require "dependabot/utils"
require "dependabot/errors"
require "dependabot/workspace"
require "dependabot"
require "dependabot/command_helpers"

module Dependabot
  module SharedHelpers # rubocop:disable Metrics/ModuleLength
    extend T::Sig

    Command = T.type_alias { T.any(String, T::Array[String]) }
    CommandArguments = T.type_alias { T::Array[T.any(String, T::Array[String])] }
    ErrorContext = T.type_alias { T::Hash[Symbol, Object] }
    ExconOptions = T.type_alias { T::Hash[Symbol, Object] }
    HelperResponse = T.type_alias { T::Hash[String, Object] }
    USER_AGENT = T.let(
      "dependabot-core/#{Dependabot::VERSION} " \
      "#{Excon::USER_AGENT} ruby/#{RUBY_VERSION} " \
      "(#{RUBY_PLATFORM}) " \
      "(+https://github.com/dependabot/dependabot-core)".freeze,
      String
    )
    SIGKILL = 9

    sig do
      type_parameters(:T)
        .params(
          directory: String,
          repo_contents_path: T.nilable(String),
          block: T.proc.params(arg0: T.any(Pathname, String)).returns(T.type_parameter(:T))
        )
        .returns(T.type_parameter(:T))
    end
    def self.in_a_temporary_repo_directory(directory = "/", repo_contents_path = nil, &block)
      if repo_contents_path
        # If a workspace has been defined to allow orcestration of the git repo
        # by the runtime we should defer to it, otherwise we prepare the folder
        # for direct use and yield.
        if Dependabot::Workspace.active_workspace
          T.must(Dependabot::Workspace.active_workspace).change(&block)
        else
          path = Pathname.new(File.join(repo_contents_path, directory)).expand_path
          reset_git_repo(repo_contents_path)
          # Handle missing directories by creating an empty one and relying on the
          # file fetcher to raise a DependencyFileNotFound error
          FileUtils.mkdir_p(path)

          Dir.chdir(path) { yield(path) }
        end
      else
        in_a_temporary_directory(directory, &block)
      end
    end

    sig do
      type_parameters(:T)
        .params(
          directory: String,
          _block: T.proc.params(arg0: T.any(Pathname, String)).returns(T.type_parameter(:T))
        )
        .returns(T.type_parameter(:T))
    end
    def self.in_a_temporary_directory(directory = "/", &_block)
      FileUtils.mkdir_p(Utils::BUMP_TMP_DIR_PATH)
      tmp_dir = Dir.mktmpdir(Utils::BUMP_TMP_FILE_PREFIX, Utils::BUMP_TMP_DIR_PATH)
      path = Pathname.new(File.join(tmp_dir, directory)).expand_path

      begin
        path = Pathname.new(File.join(tmp_dir, directory)).expand_path
        FileUtils.mkpath(path)
        Dir.chdir(path) { yield(path) }
      ensure
        FileUtils.rm_rf(tmp_dir)
      end
    end

    class HelperSubprocessFailed < Dependabot::DependabotError
      extend T::Sig
      include Dependabot::HasSentryContext

      # Values that change between runs of the same failing command. Replacing them keeps
      # identical failures in one Sentry issue when no explicit fingerprint is given.
      FINGERPRINT_NORMALIZERS = T.let(
        [
          [%r{\b[a-z][a-z0-9+.-]*://[^\s"']+}i, "<url>"],
          [%r{(?:/home/dependabot|/tmp|/private/var/folders|/var/folders)(?:/[^\s"']*)?(?![^\s"'])}, "<path>"],
          [%r{(?<=[\w/])@v?\d+(?:\.[\w+-]+)*}, "@<version>"]
        ].freeze,
        T::Array[[Regexp, String]]
      )

      sig { params(command: String).returns(String) }
      def self.normalize_fingerprint(command)
        FINGERPRINT_NORMALIZERS.reduce(command.strip) do |fingerprint, (pattern, placeholder)|
          fingerprint.gsub(pattern, placeholder)
        end
      end

      sig { returns(String) }
      attr_reader :error_class

      sig { returns(ErrorContext) }
      attr_reader :error_context

      sig { returns(T.nilable(T::Array[String])) }
      attr_reader :trace

      sig do
        params(
          message: String,
          error_context: ErrorContext,
          error_class: T.nilable(String),
          trace: T.nilable(T::Array[String])
        ).void
      end
      def initialize(message:, error_context:, error_class: nil, trace: nil)
        super(message)
        @error_class = T.let(error_class || "HelperSubprocessFailed", String)
        @error_context = error_context
        @fingerprint = T.let(fingerprint_for(error_context), T.nilable(String))
        @trace = trace
      end

      sig { override.returns(ErrorContext) }
      def sentry_context
        { fingerprint: [@fingerprint], extra: @error_context.except(:stderr_output, :fingerprint) }
      end

      private

      sig { params(error_context: ErrorContext).returns(T.nilable(String)) }
      def fingerprint_for(error_context)
        fingerprint = error_context[:fingerprint]
        return fingerprint if fingerprint.is_a?(String)

        command = error_context[:command]
        command.is_a?(String) ? self.class.normalize_fingerprint(command) : nil
      end
    end

    # Escapes all special characters, e.g. = & | <>
    sig { params(command: String).returns(String) }
    def self.escape_command(command)
      CommandHelpers.escape_command(command)
    end

    sig do
      params(command: Command, allow_unsafe_shell_command: T::Boolean)
        .returns([CommandArguments, String])
    end
    def self.prepare_command(command, allow_unsafe_shell_command:)
      unless command.is_a?(Array)
        prepared_command = allow_unsafe_shell_command ? command : escape_command(command)
        return [[prepared_command], prepared_command]
      end

      raise ArgumentError, "command must not be empty" if command.empty?
      if allow_unsafe_shell_command
        raise ArgumentError, "allow_unsafe_shell_command cannot be used with an argument vector"
      end

      executable = T.must(command.first)
      [[[executable, executable], *command.drop(1)], Shellwords.join(command)]
    end
    private_class_method :prepare_command

    # rubocop:disable Metrics/MethodLength
    # rubocop:disable Metrics/AbcSize
    sig do
      params(
        command: String,
        function: String,
        args: Object,
        env: T.nilable(T::Hash[String, String]),
        stderr_to_stdout: T::Boolean,
        allow_unsafe_shell_command: T::Boolean,
        error_class: T.class_of(HelperSubprocessFailed),
        timeout: Integer
      )
        .returns(Object)
    end
    def self.run_helper_subprocess(
      command:,
      function:,
      args:,
      env: nil,
      stderr_to_stdout: false,
      allow_unsafe_shell_command: false,
      error_class: HelperSubprocessFailed,
      timeout: CommandHelpers::TIMEOUTS::DEFAULT
    )
      start = Time.now
      stdin_data = T.cast(JSON.dump(function: function, args: args), String)
      cmd = allow_unsafe_shell_command ? command : escape_command(command)

      # NOTE: For debugging native helpers in specs and dry-run: outputs the
      # bash command to run in the tmp directory created by
      # in_a_temporary_directory
      if ENV["DEBUG_FUNCTION"] == function
        puts helper_subprocess_bash_command(stdin_data: stdin_data, command: cmd, env: env)
        # Pause execution so we can run helpers inside the temporary directory
        require "debug"
        binding.break # rubocop:disable Lint/Debugger
      end

      env_cmd = [env, cmd].compact
      raw_stdout, raw_stderr, process = CommandHelpers.capture3_with_timeout(
        env_cmd,
        stdin_data: stdin_data,
        timeout: timeout
      )
      stdout = T.let(raw_stdout || "", String)
      stderr = T.let(raw_stderr || "", String)
      time_taken = Time.now - start

      if ENV["DEBUG_HELPERS"] == "true"
        sanitized_env_cmd = [sanitize_env_for_logging(env), cmd].compact
        puts sanitized_env_cmd
        puts function
        puts stdout
        puts stderr
      end

      # Some package managers output useful stuff to stderr instead of stdout so
      # we want to parse this, most package manager will output garbage here so
      # would mess up json response from stdout
      stdout = "#{stderr}\n#{stdout}" if stderr_to_stdout

      error_context = {
        command: command,
        function: function,
        args: args,
        time_taken: time_taken,
        stderr_output: stderr[0..50_000], # Truncate to ~100kb
        process_exit_value: process.to_s,
        process_termsig: process&.termsig
      }

      check_out_of_memory_error(stderr, error_context, error_class)

      begin
        response = parse_helper_response(stdout)
        return response["result"] if process&.success?

        message, helper_error_class, trace = parse_helper_error(response)

        raise error_class.new(
          message: message,
          error_class: helper_error_class,
          error_context: error_context,
          trace: trace
        )
      rescue JSON::ParserError
        raise handle_json_parse_error(stdout, stderr, error_context, error_class)
      rescue TypeError => e
        raise error_class.new(
          message: e.message,
          error_class: e.class.name,
          error_context: error_context
        )
      end
    end

    sig { params(stdout: String).returns(HelperResponse) }
    def self.parse_helper_response(stdout)
      T.cast(JSON.parse(stdout), HelperResponse)
    end
    private_class_method :parse_helper_response

    sig { params(response: HelperResponse).returns([String, T.nilable(String), T.nilable(T::Array[String])]) }
    def self.parse_helper_error(response)
      message = response["error"]
      raise TypeError, "helper error must be a string" unless message.is_a?(String)

      helper_error_class = response["error_class"]
      unless helper_error_class.nil? || helper_error_class.is_a?(String)
        raise TypeError, "helper error class must be a string or nil"
      end

      trace = response["trace"]
      unless trace.nil? || (trace.is_a?(Array) && trace.all?(String))
        raise TypeError, "helper trace must be an array of strings or nil"
      end

      [message, helper_error_class, T.cast(response["trace"], T.nilable(T::Array[String]))]
    end
    private_class_method :parse_helper_error

    sig do
      params(
        stdout: String,
        stderr: String,
        error_context: ErrorContext,
        error_class: T.class_of(HelperSubprocessFailed)
      )
        .returns(HelperSubprocessFailed)
    end
    def self.handle_json_parse_error(stdout, stderr, error_context, error_class)
      # If the JSON is invalid, the helper has likely failed
      # We should raise a more helpful error message
      message = if !stdout.strip.empty?
                  stdout
                elsif !stderr.strip.empty?
                  stderr
                else
                  "No output from command"
                end
      error_class.new(
        message: message,
        error_class: "JSON::ParserError",
        error_context: error_context
      )
    end

    # rubocop:enable Metrics/MethodLength
    sig do
      params(
        stderr: T.nilable(String),
        error_context: ErrorContext,
        error_class: T.class_of(HelperSubprocessFailed)
      ).void
    end
    def self.check_out_of_memory_error(stderr, error_context, error_class)
      return unless stderr&.include?("JavaScript heap out of memory")

      raise error_class.new(
        message: "JavaScript heap out of memory",
        error_class: "Dependabot::OutOfMemoryError",
        error_context: error_context
      )
    end

    sig { returns(T::Array[T.class_of(Excon::Middleware::Base)]) }
    def self.excon_middleware
      T.must(T.cast(Excon.defaults, T::Hash[Symbol, T::Array[T.class_of(Excon::Middleware::Base)]])[:middlewares]) +
        [Excon::Middleware::Decompress] +
        [Excon::Middleware::RedirectFollower]
    end

    sig { params(headers: T.nilable(T::Hash[String, String])).returns(T::Hash[String, String]) }
    def self.excon_headers(headers = nil)
      headers ||= {}
      {
        "User-Agent" => USER_AGENT
      }.merge(headers)
    end

    sig { params(options: T.nilable(ExconOptions)).returns(ExconOptions) }
    def self.excon_defaults(options = nil)
      options ||= {}
      headers = T.cast(options.delete(:headers), T.nilable(T::Hash[String, String]))
      {
        instrumentor: Dependabot::SimpleInstrumentor,
        connect_timeout: 5,
        write_timeout: 5,
        read_timeout: 20,
        retry_limit: 4, # Excon defaults to four retries, but let's set it explicitly for clarity
        omit_default_port: true,
        middlewares: excon_middleware,
        headers: excon_headers(headers)
      }.merge(options)
    end

    sig do
      type_parameters(:T)
        .params(
          credentials: T::Array[Dependabot::Credential],
          _block: T.proc.returns(T.type_parameter(:T))
        )
        .returns(T.type_parameter(:T))
    end
    def self.with_git_configured(credentials:, &_block)
      safe_directories = find_safe_directories

      FileUtils.mkdir_p(Utils::BUMP_TMP_DIR_PATH)

      previous_config = ENV.fetch("GIT_CONFIG_GLOBAL", nil)
      # adding a random suffix to avoid conflicts when running in parallel
      # some package managers like bundler will modify the global git config
      random_suffix = SecureRandom.hex(16)
      git_config_global_path = File.expand_path("#{random_suffix}.gitconfig", Utils::BUMP_TMP_DIR_PATH)
      git_store_path = File.join(Dir.pwd, "#{random_suffix}.git.store")
      previous_terminal_prompt = ENV.fetch("GIT_TERMINAL_PROMPT", nil)

      begin
        ENV["GIT_CONFIG_GLOBAL"] = git_config_global_path
        ENV["GIT_TERMINAL_PROMPT"] = "false"
        configure_git_to_use_https_with_credentials(
          credentials,
          safe_directories,
          git_config_global_path,
          git_store_path
        )
        yield
      ensure
        ENV["GIT_CONFIG_GLOBAL"] = previous_config
        ENV["GIT_TERMINAL_PROMPT"] = previous_terminal_prompt
      end
    rescue Errno::ENOSPC => e
      raise Dependabot::OutOfDisk, e.message
    ensure
      FileUtils.rm_f(T.must(git_config_global_path))
      FileUtils.rm_f(T.must(git_store_path))
    end

    # Handle SCP-style git URIs
    sig { params(uri: String).returns(String) }
    def self.scp_to_standard(uri)
      return uri unless uri.start_with?("git@")

      "https://#{T.must(uri.split('git@').last).sub(%r{:/?}, '/')}"
    end

    sig { returns(String) }
    def self.credential_helper_path
      File.join(__dir__, "../../bin/git-credential-store-immutable")
    end

    sig do
      params(
        credentials: T::Array[Dependabot::Credential],
        safe_directories: T::Array[String],
        git_config_global_path: String,
        git_store_path: String
      ).void
    end
    def self.configure_git_to_use_https_with_credentials(
      credentials,
      safe_directories,
      git_config_global_path,
      git_store_path
    )
      File.open(git_config_global_path, "w") do |file|
        file << "# Generated by dependabot/dependabot-core"
      end

      # Then add a file-based credential store that loads a file in this repo.
      # Under the hood this uses git credential-store, but it's invoked through
      # a wrapper binary that only allows non-mutating commands. Without this,
      # whenever the credentials are deemed to be invalid, they're erased.
      run_shell_command(
        "git config --global credential.helper " \
        "'!#{credential_helper_path} --file #{git_store_path}'",
        allow_unsafe_shell_command: true,
        fingerprint: "git config --global credential.helper '<helper_command>'"
      )

      deduped_credentials, hosts = deduped_credentials_and_hosts(credentials)

      # The safe.directory entries and url.*.insteadOf rewrite rules are
      # entirely determined by `safe_directories` and `hosts`, and unlike the
      # credential.helper line above they don't embed any of this call's
      # random, per-invocation file paths. Since the same set of hosts and
      # safe directories is typically reused across many `with_git_configured`
      # calls within a single job, we memoize the generated config for the
      # lifetime of the process (i.e. for the job) instead of re-running the
      # underlying `git config --global ...` subprocesses every time. The
      # cache is keyed on its inputs, so it can never return stale content and
      # naturally starts empty again in the next job's process.
      File.open(git_config_global_path, "a") do |file|
        file << static_git_config_for(safe_directories, hosts)
      end

      File.write(git_store_path, git_store_content(deduped_credentials))
    end
    # rubocop:enable Metrics/AbcSize

    # Determines the deduplicated credential list (picking a single, deliberately
    # added github.com credential when several are present) alongside the list of
    # hosts that need url.*.insteadOf rewrite rules.
    sig do
      params(credentials: T::Array[Dependabot::Credential])
        .returns([T::Array[Dependabot::Credential], T::Array[String]])
    end
    def self.deduped_credentials_and_hosts(credentials)
      github_credentials = github_source_credentials(credentials)

      # If multiple credentials are specified for github.com, pick the one that
      # *isn't* just an app token (since it must have been added deliberately)
      github_credential =
        github_credentials.find { |c| !c["password"]&.start_with?("v1.") } ||
        github_credentials.first

      deduped_credentials = credentials -
                            github_credentials +
                            [github_credential].compact

      hosts = hosts_needing_https_rewrite(deduped_credentials, needs_github_fallback: github_credential.nil?)

      [deduped_credentials, hosts]
    end
    private_class_method :deduped_credentials_and_hosts

    sig do
      params(credentials: T::Array[Dependabot::Credential]).returns(T::Array[Dependabot::Credential])
    end
    def self.github_source_credentials(credentials)
      credentials.select do |c|
        c["type"] == "git_source" && c["host"] == "github.com" && c["password"] && c["username"]
      end
    end
    private_class_method :github_source_credentials

    sig do
      params(
        deduped_credentials: T::Array[Dependabot::Credential],
        needs_github_fallback: T::Boolean
      ).returns(T::Array[String])
    end
    def self.hosts_needing_https_rewrite(deduped_credentials, needs_github_fallback:)
      hosts = deduped_credentials
              .select { |c| c["type"] == "git_source" }
              .filter_map { |c| c["host"] }
      # Make sure we always have https alternatives for github.com.
      hosts << "github.com" if needs_github_fallback
      hosts
    end
    private_class_method :hosts_needing_https_rewrite

    sig { returns(T::Hash[String, String]) }
    def self.static_git_config_cache
      @static_git_config_cache ||= T.let({}, T.nilable(T::Hash[String, String]))
    end
    private_class_method :static_git_config_cache

    sig { returns(Mutex) }
    def self.static_git_config_cache_mutex
      @static_git_config_cache_mutex ||= T.let(Mutex.new, T.nilable(Mutex))
    end
    private_class_method :static_git_config_cache_mutex

    # Builds (or reuses a cached copy of) the safe.directory and
    # url.*.insteadOf portion of the global git config for the given
    # `safe_directories`/`hosts`. This is safe to share across calls because
    # it never depends on any per-call credential material or file paths.
    sig { params(safe_directories: T::Array[String], hosts: T::Array[String]).returns(String) }
    def self.static_git_config_for(safe_directories, hosts)
      cache_key = Digest::SHA256.hexdigest([safe_directories.sort, hosts.uniq.sort].to_json)

      static_git_config_cache_mutex.synchronize do
        static_git_config_cache[cache_key] ||= build_static_git_config(safe_directories, hosts)
      end
    end
    private_class_method :static_git_config_for

    sig { params(safe_directories: T::Array[String], hosts: T::Array[String]).returns(String) }
    def self.build_static_git_config(safe_directories, hosts)
      content = +""

      # see https://github.blog/2022-04-12-git-security-vulnerability-announced/
      unless safe_directories.empty?
        content << "[safe]\n"
        safe_directories.each { |path| content << "\tdirectory = #{path}\n" }
      end

      hosts.uniq.each { |host| content << url_insteadof_config(host) }

      content
    end
    private_class_method :build_static_git_config

    sig { params(host: String).returns(String) }
    def self.url_insteadof_config(host)
      # NOTE: we use --global here (rather than --system) so that Dependabot
      # can be run without privileged access. This mirrors what
      # `git config --global --add url.https://<host>/.insteadOf <pattern>`
      # would write to the global config file.
      <<~CONFIG
        [url "https://#{host}/"]
        \tinsteadOf = ssh://git@#{host}/
        \tinsteadOf = ssh://git@#{host}:
        \tinsteadOf = git@#{host}:
        \tinsteadOf = git@#{host}/
        \tinsteadOf = git://#{host}/
      CONFIG
    end
    private_class_method :url_insteadof_config

    sig { params(credentials: T::Array[Credential]).returns(String) }
    def self.git_store_content(credentials)
      credentials.each_with_object(+"") do |credential, content|
        next unless credential["type"] == "git_source"

        host = credential["host"]
        next unless host

        content << authenticated_git_url(
          username: credential["username"],
          password: credential["password"],
          host: host
        ) << "\n"
      end
    end
    private_class_method :git_store_content

    sig { params(username: T.nilable(String), password: T.nilable(String), host: String).returns(String) }
    def self.authenticated_git_url(username:, password:, host:)
      credentials = username && password ? "#{username}:#{password}@" : ""

      "https://#{credentials}#{host}"
    end
    private_class_method :authenticated_git_url

    sig { params(path: String).void }
    def self.reset_git_repo(path)
      Dir.chdir(path) do
        run_shell_command("git reset HEAD --hard")
        run_shell_command("git clean -fx")
      end
    end

    sig { returns(T::Array[String]) }
    def self.find_safe_directories
      # to preserve safe directories from global .gitconfig
      output, process = Open3.capture2("git config --global --get-all safe.directory")
      safe_directories = []
      safe_directories = output.split("\n").compact if process.success?
      safe_directories
    end

    sig do
      params(
        command: Command,
        allow_unsafe_shell_command: T::Boolean,
        cwd: T.nilable(String),
        env: T.nilable(T::Hash[String, String]),
        fingerprint: T.nilable(String),
        stderr_to_stdout: T::Boolean,
        timeout: Integer,
        output_observer: CommandHelpers::OutputObserver
      ).returns(String)
    end
    def self.run_shell_command(
      command,
      allow_unsafe_shell_command: false,
      cwd: nil,
      env: {},
      fingerprint: nil,
      stderr_to_stdout: true,
      timeout: CommandHelpers::TIMEOUTS::DEFAULT,
      output_observer: nil
    )
      start = Time.now
      command_args, command_for_output = prepare_command(
        command,
        allow_unsafe_shell_command: allow_unsafe_shell_command
      )

      puts command_for_output if ENV["DEBUG_HELPERS"] == "true"

      opts = {}
      opts[:chdir] = cwd if cwd

      env_cmd = [env || {}, *command_args, opts].compact
      kwargs = {
        stderr_to_stdout: stderr_to_stdout,
        timeout: timeout
      }
      kwargs[:output_observer] = output_observer if output_observer

      stdout, stderr, process = CommandHelpers.capture3_with_timeout(
        env_cmd,
        **kwargs
      )

      time_taken = Time.now - start

      # Raise an error with the output from the shell session if the
      # command returns a non-zero status
      return stdout || "" if process&.success?

      error_context = {
        command: command_for_output,
        fingerprint: fingerprint,
        time_taken: time_taken,
        process_exit_value: process.to_s
      }

      check_out_of_disk_memory_error(stderr, error_context)

      raise SharedHelpers::HelperSubprocessFailed.new(
        message: stderr_to_stdout ? (stdout || "") : "#{stderr}\n#{stdout}",
        error_context: error_context
      )
    end

    sig { params(stderr: T.nilable(String), error_context: T::Hash[Symbol, String]).void }
    def self.check_out_of_disk_memory_error(stderr, error_context)
      if stderr&.include?("No space left on device") || stderr&.include?("Out of diskspace")
        raise HelperSubprocessFailed.new(
          message: "No space left on device",
          error_class: "Dependabot::OutOfDisk",
          error_context: error_context
        )
      elsif stderr&.include?("MemoryError")
        raise HelperSubprocessFailed.new(
          message: "MemoryError",
          error_class: "Dependabot::OutOfMemory",
          error_context: error_context
        )
      end
    end

    sig { params(command: String, stdin_data: String, env: T.nilable(T::Hash[String, String])).returns(String) }
    def self.helper_subprocess_bash_command(command:, stdin_data:, env:)
      escaped_stdin_data = stdin_data.gsub("\"", "\\\"")
      env_keys = env ? env.compact.map { |k, v| "#{k}=#{v}" }.join(" ") + " " : ""
      "$ cd #{Dir.pwd} && echo \"#{escaped_stdin_data}\" | #{env_keys}#{command}"
    end
    private_class_method :helper_subprocess_bash_command

    sig { params(env: T.nilable(T::Hash[String, String])).returns(T.nilable(T::Hash[String, String])) }
    def self.sanitize_env_for_logging(env)
      return nil if env.nil?

      env.transform_keys(&:to_s).each_with_object({}) do |(key, value), result|
        result[key] = if key.match?(/TOKEN|(?:^|_)KEY\z/i)
                        "<redacted>"
                      else
                        value
                      end
      end
    end
  end
end
