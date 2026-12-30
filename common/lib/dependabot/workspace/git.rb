# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/workspace/base"
require "dependabot/workspace/change_attempt"

module Dependabot
  module Workspace
    class Git < Base
      extend T::Sig
      extend T::Helpers

      USER = "dependabot[bot]"
      EMAIL = T.let("#{USER}@users.noreply.github.com".freeze, String)

      sig { returns(String) }
      attr_reader :initial_head_sha

      sig { params(path: T.any(Pathname, String)).void }
      def initialize(path)
        super
        @initial_head_sha = T.let(head_sha, String)
        configure_git
      end

      sig { returns(T::Boolean) }
      def changed?
        changes.any? || !changed_files(ignored_mode: "no").empty?
      end

      sig { override.returns(String) }
      def to_patch
        run_shell_command(
          "git diff --patch #{@initial_head_sha}.. .",
          fingerprint: "git diff --path <initial_head_sha>.. ."
        )
      end

      sig { override.returns(NilClass) }
      def reset!
        reset(initial_head_sha)
        clean
        run_shell_command("git stash clear")
        @change_attempts = []

        nil
      end

      sig do
        override
          .params(memo: T.nilable(String))
          .returns(T.nilable(T::Array[Dependabot::Workspace::ChangeAttempt]))
      end
      def store_change(memo = nil)
        return nil if changed_files(ignored_mode: "no").empty?

        debug("store_change - before: #{current_commit}")
        sha = commit(memo)

        change_attempts << ChangeAttempt.new(self, id: sha, memo: memo)
      ensure
        debug("store_change - after: #{current_commit}")
      end

      protected

      sig do
        override
          .params(memo: T.nilable(String), error: T.nilable(StandardError))
          .returns(T.nilable(T::Array[Dependabot::Workspace::ChangeAttempt]))
      end
      def capture_failed_change_attempt(memo = nil, error = nil)
        return nil if changed_files(ignored_mode: "matching").empty?

        sha = stash(memo)
        change_attempts << ChangeAttempt.new(self, id: sha, memo: memo, error: error)
      end

      private

      sig { returns(String) }
      def configure_git
        run_shell_command(%(git config user.name "#{USER}"), allow_unsafe_shell_command: true)
        run_shell_command(%(git config user.email "#{EMAIL}"), allow_unsafe_shell_command: true)
      end

      sig { returns(String) }
      def head_sha
        run_shell_command("git rev-parse HEAD", stderr_to_stdout: false).strip
      end

      sig { returns(String) }
      def last_stash_sha
        run_shell_command("git rev-parse refs/stash").strip
      end

      sig { returns(String) }
      def current_commit
        # Avoid emitting the user's commit message to logs if Dependabot hasn't made any changes
        return "Initial SHA: #{initial_head_sha}" if changes.empty?

        # Prints out the last commit in the format "<short-ref> <commit-message>"
        run_shell_command(%(git log -1 --pretty="%h% B"), allow_unsafe_shell_command: true).strip
      end

      # Changes inside a submodule's working tree (for example a submodule that was
      # only partly cloned because another submodule could not be fetched) can't be
      # committed from the outer repository, so they are left out. A submodule that
      # points at a different commit is still reported.
      sig { params(ignored_mode: String).returns(String) }
      def changed_files(ignored_mode: "traditional")
        run_shell_command(
          "git status --untracked-files=all --ignored=#{ignored_mode} --ignore-submodules=dirty --short .",
          fingerprint: "git status --untracked-files=all --ignored=<ignored_mode> --ignore-submodules=dirty --short ."
        ).strip
      end

      sig { params(memo: T.nilable(String)).returns(String) }
      def stash(memo = nil)
        msg = memo || "workspace change attempt"
        run_shell_command("git add --all --force .", fingerprint: "git add --all --force .")
        run_shell_command(
          %(git stash push --all -m "#{msg}"),
          fingerprint: "git stash push --all -m \"<msg>\"",
          allow_unsafe_shell_command: true
        )

        last_stash_sha
      end

      sig { params(memo: T.nilable(String)).returns(String) }
      def commit(memo = nil)
        run_shell_command(["git", "add", "--", path.to_s], fingerprint: "git add -- <path>")

        msg = memo || "workspace change"
        run_shell_command(
          %(git commit -m "#{msg}"),
          fingerprint: "git commit -m \"<msg>\"",
          allow_unsafe_shell_command: true
        )

        head_sha
      end

      sig { params(sha: String).returns(String) }
      def reset(sha)
        run_shell_command(
          "git reset --hard #{sha}",
          fingerprint: "git reset --hard <sha>"
        )
      end

      sig { override.returns(String) }
      def clean
        run_shell_command("git clean -fx .")
      end

      sig do
        params(
          command: SharedHelpers::Command,
          allow_unsafe_shell_command: T::Boolean,
          cwd: T.nilable(String),
          env: T.nilable(T::Hash[String, String]),
          fingerprint: T.nilable(String),
          stderr_to_stdout: T::Boolean,
          timeout: Integer,
          output_observer: CommandHelpers::OutputObserver
        ).returns(String)
      end
      def run_shell_command(
        command,
        allow_unsafe_shell_command: false,
        cwd: nil,
        env: {},
        fingerprint: nil,
        stderr_to_stdout: true,
        timeout: CommandHelpers::TIMEOUTS::DEFAULT,
        output_observer: nil
      )
        Dir.chdir(path) do
          SharedHelpers.run_shell_command(
            command,
            allow_unsafe_shell_command: allow_unsafe_shell_command,
            cwd: cwd,
            env: env,
            fingerprint: fingerprint,
            stderr_to_stdout: stderr_to_stdout,
            timeout: timeout,
            output_observer: output_observer
          )
        end
      end

      sig { params(message: String).void }
      def debug(message)
        Dependabot.logger.debug("[workspace] #{message}")
      end
    end
  end
end
