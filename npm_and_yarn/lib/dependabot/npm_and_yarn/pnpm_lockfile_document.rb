# typed: strict
# frozen_string_literal: true

require "tmpdir"
require "yaml"
require "sorbet-runtime"
require "dependabot/errors"
require "dependabot/shared_helpers"
require "dependabot/npm_and_yarn/helpers"
require "dependabot/npm_and_yarn/native_helpers"

module Dependabot
  module NpmAndYarn
    # A pnpm lockfile's v9 sections. v13 is read by pnpm's native reader; older
    # formats are YAML, taking the last document since pnpm 11+ may prepend an env one.
    module PnpmLockfileDocument
      extend T::Sig

      MIN_LOCKFILE_VERSION_FOR_NAPI = 13.0
      LOCKFILE_NAME = "pnpm-lock.yaml"

      sig { params(content: String).returns(T::Hash[String, Object]) }
      def self.read(content)
        return {} if content.strip.empty?

        version = Helpers.pnpm_lockfile_version_in(content)
        document = if version && version.to_f >= MIN_LOCKFILE_VERSION_FOR_NAPI
                     engine_document(content)
                   else
                     YAML.safe_load_stream(content).last
                   end
        document.is_a?(Hash) ? document : {}
      end

      sig { params(content: String).returns(Object) }
      def self.engine_document(content)
        Dir.mktmpdir("dependabot-pnpm-lockfile") do |dir|
          File.write(File.join(dir, LOCKFILE_NAME), content)
          SharedHelpers.run_helper_subprocess(
            command: NativeHelpers.helper_path,
            function: "pnpm:readLockfileDocument",
            args: [dir]
          )
        end
      rescue SharedHelpers::HelperSubprocessFailed => e
        raise Dependabot::DependencyFileNotParseable.new(LOCKFILE_NAME, e.message)
      end
      private_class_method :engine_document
    end
  end
end
