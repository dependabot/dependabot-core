# typed: strong
# frozen_string_literal: true

require "dependabot/npm_and_yarn/helpers"
require "dependabot/npm_and_yarn/package/registry_finder"
require "dependabot/npm_and_yarn/pnpm_error_message"
require "dependabot/npm_and_yarn/registry_parser"
require "dependabot/npm_and_yarn/version"
require "dependabot/shared_helpers"

module Dependabot
  module NpmAndYarn
    class FileUpdater < Dependabot::FileUpdaters::Base
      # rubocop:disable Metrics/ClassLength
      class PnpmLockfileUpdater
        extend T::Sig

        require_relative "npmrc_builder"
        require "dependabot/npm_and_yarn/pnpm_resolutions"
        require_relative "package_json_updater"

        sig do
          params(
            dependencies: T::Array[Dependabot::Dependency],
            dependency_files: T::Array[Dependabot::DependencyFile],
            repo_contents_path: T.nilable(String),
            credentials: T::Array[Dependabot::Credential],
            security_updates_only: T::Boolean,
            release_age_days: T.nilable(Integer)
          ).void
        end
        def initialize(
          dependencies:,
          dependency_files:,
          repo_contents_path:,
          credentials:,
          security_updates_only: false,
          release_age_days: nil
        )
          @dependencies = dependencies
          @dependency_files = dependency_files
          @repo_contents_path = repo_contents_path
          @credentials = credentials
          @security_updates_only = security_updates_only
          @unpinned_dependency_names = T.let([], T::Array[String])
          @release_age_days = release_age_days
          @trust_existing_lockfile = T.let(nil, T.nilable(T::Boolean))
          @error_handler = T.let(
            PnpmErrorHandler.new(
              dependencies: dependencies,
              dependency_files: dependency_files
            ),
            PnpmErrorHandler
          )
        end

        sig do
          params(
            pnpm_lock: Dependabot::DependencyFile,
            updated_pnpm_workspace_content: T.nilable(T::Hash[String, T.nilable(String)])
          ).returns(String)
        end
        def updated_pnpm_lock_content(pnpm_lock, updated_pnpm_workspace_content: nil)
          @updated_pnpm_lock_content ||= T.let(
            {},
            T.nilable(T::Hash[String, String])
          )
          return T.must(@updated_pnpm_lock_content[pnpm_lock.name]) if @updated_pnpm_lock_content[pnpm_lock.name]

          new_content = run_pnpm_update(
            pnpm_lock: pnpm_lock,
            updated_pnpm_workspace_content: updated_pnpm_workspace_content
          )
          @updated_pnpm_lock_content[pnpm_lock.name] = new_content
        rescue SharedHelpers::HelperSubprocessFailed => e
          handle_pnpm_lock_updater_error(e, pnpm_lock)
        end

        # Runs a pnpm command under the same release-age gate as the lockfile update: the Dependabot cooldown,
        # the repository's own window, the security-update bypass, and the lockfile-verification handling. The
        # update checker uses it for its probes so a version is judged the way the update will judge it.
        sig { params(cmd: String, fingerprint: T.nilable(String)).returns(T.nilable(String)) }
        def run_command_under_release_age_gate(cmd, fingerprint = nil)
          run_pnpm_command_with_release_age_gate(cmd, fingerprint)
        end

        private

        sig { returns(T::Array[Dependabot::Dependency]) }
        attr_reader :dependencies

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        attr_reader :dependency_files

        sig { returns(T.nilable(String)) }
        attr_reader :repo_contents_path

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig { returns(T::Boolean) }
        def security_updates_only?
          @security_updates_only
        end

        sig { returns(PnpmErrorHandler) }
        attr_reader :error_handler

        IRRESOLVABLE_PACKAGE = "ERR_PNPM_NO_MATCHING_VERSION"
        INVALID_REQUIREMENT = "ERR_PNPM_SPEC_NOT_SUPPORTED_BY_ANY_RESOLVER"

        # pnpm introduced the `minimumReleaseAge` release-age gate in 10.16 and the
        # `minimumReleaseAgeStrict` toggle in 11.0; older versions ignore them.
        PNPM_MINIMUM_RELEASE_AGE_VERSION = "10.16"
        PNPM_MINIMUM_RELEASE_AGE_STRICT_VERSION = "11.0"
        # pnpm 10.x ignores minimumReleaseAge when shared-workspace-lockfile is
        # disabled (pnpm/pnpm#10008); the fix ships in pnpm 11.
        PNPM_WORKSPACE_RELEASE_AGE_FIX_VERSION = "11.0"
        # pnpm 11 stopped reading non-registry settings (e.g. minimum-release-age)
        # from .npmrc, so a .npmrc release-age gate is only effective on pnpm 10.x.
        PNPM_NPMRC_RELEASE_AGE_DROPPED_VERSION = "11.0"
        # `trustLockfile` (pnpm 11.3) skips the verification pass that re-applies
        # minimumReleaseAge/trustPolicy to entries already in the lockfile, without
        # relaxing the gate for versions pnpm resolves now.
        PNPM_TRUST_LOCKFILE_VERSION = "11.3"
        # pnpm-workspace.yaml settings that govern verification of loaded lockfile
        # entries, and so must not be overridden by `trustLockfile=true`.
        LOCKFILE_VERIFICATION_SETTINGS = %w(trustLockfile trustPolicy).freeze
        # `--config.*` keys are passed in kebab-case: pnpm 10.16 through 11.x reads
        # either spelling on the command line, but pnpm 12 silently ignores
        # camelCase there. (pnpm-workspace.yaml is the opposite: every version reads
        # only camelCase keys from it.)
        STRICT_RELEASE_AGE_OFF = "--config.minimum-release-age-strict=false"
        TRUST_LOCKFILE_ON = "--config.trust-lockfile=true"
        TRUST_LOCKFILE_OFF = "--config.trust-lockfile=false"

        UNREACHABLE_GIT = %r{Command failed with exit code 128: git ls-remote (?<url>.*github\.com/[^/]+/[^ ]+)}
        # pnpm 11 and 12 name the dependency's specifier, not the repository URL
        ERR_PNPM_GIT_RESOLVE_FAILED = /ERR_PNPM_GIT_RESOLVE_FAILED/
        GIT_RESOLVE_FAILED_SPECIFIER = /Failed to resolve git dependency "(?<specifier>[^"]+)"/
        UNREACHABLE_GIT_V8 = %r{ERR_PNPM_FETCH_404[ [^:print]]+GET (?<url>https://codeload\.github\.com/[^/]+/[^/]+)/}
        FORBIDDEN_PACKAGE = /ERR_PNPM_FETCH_403[ [^:print]]+GET (?<dependency_url>.*): Forbidden - 403/
        MISSING_PACKAGE = /ERR_PNPM_FETCH_404[ [^:print]]+GET (?<dependency_url>.*): (?:Not Found)? - 404/
        UNAUTHORIZED_PACKAGE = /ERR_PNPM_FETCH_401[ [^:print]]+GET (?<dependency_url>.*): Unauthorized - 401/

        # ERR_PNPM_FETCH ERROR CODES
        ERR_PNPM_FETCH_401 = /ERR_PNPM_FETCH_401.*GET (?<dependency_url>.*):/
        ERR_PNPM_FETCH_403 = /ERR_PNPM_FETCH_403.*GET (?<dependency_url>.*):/
        ERR_PNPM_FETCH_404 = /ERR_PNPM_FETCH_404.*GET (?<dependency_url>.*):/
        ERR_PNPM_FETCH_500 = /ERR_PNPM_FETCH_500.*GET (?<dependency_url>.*):/
        ERR_PNPM_FETCH_502 = /ERR_PNPM_FETCH_502.*GET (?<dependency_url>.*):/
        ERR_PNPM_FETCH_503 = /ERR_PNPM_FETCH_503.*GET (?<dependency_url>.*):/

        # ERR_PNPM_UNSUPPORTED_ENGINE
        ERR_PNPM_UNSUPPORTED_ENGINE = /ERR_PNPM_UNSUPPORTED_ENGINE/
        PACAKGE_MANAGER = /Your (?<pkg_mgr>.*) version is incompatible with/
        VERSION_REQUIREMENT = /Expected version: (?<supported_ver>.*)\nGot: (?<detected_ver>.*)\n/
        # pnpm 12 lists only the engines that failed, as JSON-like objects, on the error line (normalized to start with
        # its code): `Unsupported engine for <dir>: wanted: {"node":">=26"} (current: {"node":"24.22.3"})`. The same
        # text can come before it as a `[WARN]` line, which is not what failed. The subject is the project's absolute
        # path, or `dependabot_tmp_dir` where a temporary checkout path is redacted; a dependency is named instead
        # (`<name>@<version>`) and is not a requirement of the repository.
        UNSUPPORTED_ENGINE_LINE = "[ERR_PNPM_UNSUPPORTED_ENGINE] Unsupported engine for "
        PROJECT_SUBJECTS = ["/", "dependabot_tmp_dir:", "dependabot_tmp_dir/"].freeze
        # pnpm writes strings with Rust's debug escapes, such as `\u{a0}` and `\0`, which JSON does not accept. Each
        # escape is matched as a pair from the left, so an escaped backslash is kept.
        RUST_ESCAPE = /\\(u\{\h{1,6}\}|.)/m
        UNSUPPORTED_ENGINE_WANTED = ": wanted: "
        UNSUPPORTED_ENGINE_CURRENT = " (current: "
        ENGINE_TOOL_NAMES = T.let({ "node" => "Node" }.freeze, T::Hash[String, String])

        # No version of a package that pnpm has to resolve is old enough for the minimumReleaseAge window. pnpm 10,
        # 11 and 12 all report a pick that is too young this way. Entries already in the lockfile that fail
        # verification are a different error (MINIMUM_RELEASE_AGE_VIOLATION), about the repo's own policy and not
        # about the update, and are not matched here.
        ERR_PNPM_RELEASE_AGE_NOT_MET = /ERR_PNPM_NO_MATURE_MATCHING_VERSION/
        # The package pnpm rejected: `<name>@<version> was published at ...` (11, 12) or
        # `Version <v> (released ...) of <name> does not meet ...` (10)
        RELEASE_AGE_REJECTED_PACKAGE = T.let(
          Regexp.union(
            %r{(?<name>@?[\w.-]+(?:/[\w.-]+)?)@[\w.+-]+ was published at},
            /Version \S+ \(released [^)]*\) of (?<name>\S+) does not meet/
          ),
          Regexp
        )

        # A lockfile entry, or a pick, inside the release-age window: lockfile verification reports
        # MINIMUM_RELEASE_AGE_VIOLATION, or tags each entry with it when other policies fail too, and a resolution
        # reports NO_MATURE_MATCHING_VERSION. Each entry reads `<name>@<version> was published at ...`.
        RELEASE_AGE_VERIFICATION_FAILED =
          /ERR_PNPM_MINIMUM_RELEASE_AGE_VIOLATION|ERR_PNPM_NO_MATURE_MATCHING_VERSION|\[MINIMUM_RELEASE_AGE_VIOLATION\]/
        RELEASE_AGE_VIOLATION_TAG = "[MINIMUM_RELEASE_AGE_VIOLATION]"
        # No leading space: an entry that fills a whole wrapped line is joined to the next line without one
        # (`<name>@<version>was published at`), since a full line reads the same as a word pnpm cut in two
        RELEASE_AGE_REJECTION_TEXT = "was published at"
        # An entry pnpm could not check, for example one with no publish time when the repo sets
        # `minimumReleaseAgeIgnoreMissingTime: false`. pnpm counts it among the failed entries.
        RELEASE_AGE_UNCHECKED_TEXT = "could not be checked against minimumReleaseAge"
        RELEASE_AGE_ENTRY_TEXT = T.let(Regexp.union(RELEASE_AGE_REJECTION_TEXT, RELEASE_AGE_UNCHECKED_TEXT), Regexp)
        RELEASE_AGE_ENTRIES_OMITTED = /(?:…|\.\.\.)\s*and \d+ more/
        # How many entries pnpm rejected, listed or not
        RELEASE_AGE_ENTRY_COUNT = /(\d+) lockfile entries failed verification/
        # Entries rejected by more than one policy; a release-age entry can be among those pnpm leaves out
        MIXED_POLICY_VERIFICATION_FAILED = /ERR_PNPM_LOCKFILE_RESOLUTION_VERIFICATION/

        ERR_PNPM_TARBALL_INTEGRITY = /ERR_PNPM_TARBALL_INTEGRITY/

        # pnpm 11 and 12 report a patch that does not apply as PATCH_FAILED, and pnpm 12 reports one it cannot
        # parse as INVALID_PATCH
        ERR_PNPM_PATCH_NOT_APPLIED = /ERR_PNPM_PATCH_(?:NOT_APPLIED|FAILED)|ERR_PNPM_INVALID_PATCH/

        # A patch is keyed by the exact version it was made for ("pkg@1.0.0"), so updating a patched package leaves its
        # patch without a package, and pnpm refuses to install while a patch is unused.
        ERR_PNPM_UNUSED_PATCH = /ERR_PNPM_UNUSED_PATCH/
        UNUSED_PATCH_LIST = /The following patches were not used: (?<patches>[^\n]+)/

        # this intermittent issue is related with Node v20
        ERR_INVALID_THIS = /ERR_INVALID_THIS/
        URL_SEARCH_PARAMS = /URLSearchParams/

        # A modules directory is present and is linked to a different store directory.
        ERR_PNPM_UNEXPECTED_STORE = /ERR_PNPM_UNEXPECTED_STORE/

        # ERR_PNPM_UNSUPPORTED_PLATFORM
        ERR_PNPM_UNSUPPORTED_PLATFORM = /ERR_PNPM_UNSUPPORTED_PLATFORM/
        PLATFORM_PACAKGE_DEP = /Unsupported platform for (?<dep>.*)\: wanted/
        PLATFORM_VERSION_REQUIREMENT = /wanted {(?<supported_ver>.*)} \(current: (?<detected_ver>.*)\)/
        PLATFORM_PACAKGE_MANAGER = "pnpm"

        INVALID_PACKAGE_SPEC = /Invalid package manager specification/

        # Metadata inconsistent error codes
        # pnpm 12 reports a registry request that fails as RESOLVING_NPM_RESOLVER_NETWORK_ERROR and metadata it
        # cannot decode as RESOLVING_NPM_RESOLVER_DECODE_ERROR
        ERR_PNPM_META_FETCH_FAIL = /ERR_PNPM_META_FETCH_FAIL|ERR_PNPM_RESOLVING_NPM_RESOLVER_NETWORK_ERROR/
        ERR_PNPM_BROKEN_METADATA_JSON = /ERR_PNPM_BROKEN_METADATA_JSON|ERR_PNPM_RESOLVING_NPM_RESOLVER_DECODE_ERROR/

        # Directory related error codes
        # pnpm 12 prints these two without their ERR_PNPM_* code, so they are matched on the message as well
        ERR_PNPM_LINKED_PKG_DIR_NOT_FOUND = /Could not install from "(?<dir>[^"]*)" as it does not exist/
        ERR_PNPM_WORKSPACE_PKG_NOT_FOUND = T.let(
          Regexp.union(
            /ERR_PNPM_WORKSPACE_PKG_NOT_FOUND/,
            /is in the dependencies but no package named ".*" is present in the workspace/
          ),
          Regexp
        )

        # pnpm 12 only reads lockfileVersion 9.x
        INCOMPATIBLE_LOCKFILE_VERSION =
          /lockfileVersion of (?<found>[\d.]+) is incompatible.*supports lockfileVersion (?<supported>[\w.]+)/m

        # pnpm-workspace.yaml has a setting this pnpm does not know (a typo, or one from another major version).
        # pnpm only fails on it when the project pins pnpm; otherwise it warns and ignores the setting.
        ERR_PNPM_UNRECOGNIZED_WORKSPACE_SETTINGS = /ERR_PNPM_UNRECOGNIZED_WORKSPACE_SETTINGS/
        UNRECOGNIZED_SETTINGS_LIST = /not recognized by this version of pnpm: (?<settings>[^\n]*)/
        # Quoted names, not the `"<name>"?` suggestions that follow "did you mean"
        UNRECOGNIZED_SETTING_NAME = /"(?<name>[^"]+)"(?=\s*(?:\(did you mean|,|\.|$))/

        # Unparsable package.json file
        ERR_PNPM_INVALID_PACKAGE_JSON = /Invalid package.json in package/

        # Invalid dependency name in package.json
        ERR_PNPM_INVALID_DEPENDENCY_NAME =
          /ERR_PNPM_INVALID_DEPENDENCY_NAME.*invalid name: "(?<dep>[^"]+)"/m

        # Unparsable lockfile
        ERR_PNPM_UNEXPECTED_PKG_CONTENT_IN_STORE = /ERR_PNPM_UNEXPECTED_PKG_CONTENT_IN_STORE/
        ERR_PNPM_OUTDATED_LOCKFILE = /ERR_PNPM_OUTDATED_LOCKFILE/

        # Peer dependencies configuration error
        ERR_PNPM_PEER_DEP_ISSUES = /ERR_PNPM_PEER_DEP_ISSUES/

        # Trust downgrade error (supply chain security)
        ERR_PNPM_TRUST_DOWNGRADE = /ERR_PNPM_TRUST_DOWNGRADE/
        TRUST_DOWNGRADE_PACKAGE = /High-risk trust downgrade for "(?<dep>[^"]+)"/

        sig do
          params(
            pnpm_lock: Dependabot::DependencyFile,
            updated_pnpm_workspace_content: T.nilable(T::Hash[String, T.nilable(String)])
          )
            .returns(String)
        end
        def run_pnpm_update(pnpm_lock:, updated_pnpm_workspace_content: nil)
          # Set dependency files and credentials for automatic env variable injection
          Helpers.dependency_files = dependency_files
          Helpers.credentials = credentials

          SharedHelpers.in_a_temporary_repo_directory(base_dir, repo_contents_path) do
            File.write(".npmrc", npmrc_content(pnpm_lock))

            SharedHelpers.with_git_configured(credentials: credentials) do
              original_content = File.read(pnpm_lock.name)

              if updated_pnpm_workspace_content
                File.write("pnpm-workspace.yaml", updated_pnpm_workspace_content["pnpm-workspace.yaml"])
              else
                run_pnpm_update_packages
              end
              # The update checker ran pnpm in this same working tree, so the
              # manifests on disk may not match the dependency files. Write
              # them so `pnpm install` resolves from the intended manifests.
              write_final_package_json_files

              run_pnpm_install

              update_again_if_lockfile_behind(pnpm_lock, catalog_update: !updated_pnpm_workspace_content.nil?)

              updated_content = File.read(pnpm_lock.name)
              if updated_content == original_content && Dependabot::Experiments.enabled?(:enable_audit_fix_fallback)
                run_pnpm_deep_update_fallback
                updated_content = File.read(pnpm_lock.name)
              end

              if updated_content == original_content && Dependabot::Experiments.enabled?(:enable_audit_fix_fallback)
                run_pnpm_audit_fix_fallback(pnpm_lock, original_content)
                updated_content = File.read(pnpm_lock.name)
              end

              # After the fallbacks: they resolve without a version too.
              verify_unpinned_updates!(original_content, updated_content) if updated_content != original_content
              verify_release_age_of_added_entries!(pnpm_lock, updated_content, updated_pnpm_workspace_content)
              updated_content
            end
          end
        end

        sig { params(deps: T::Array[Dependabot::Dependency]).returns(T.nilable(String)) }
        def run_pnpm_update_packages(deps = dependencies)
          run_pnpm_update_specs(deps.map { |d| "#{d.name}@#{d.version}" })
        rescue SharedHelpers::HelperSubprocessFailed => e
          indirect = Helpers.pnpm_indirect_dependency_names(e.message)
          raise if indirect.empty?

          # pnpm 11.23+ refuses to pin a package no manifest declares. Older pnpm
          # ignored the version for such packages, so drop it and let pnpm resolve
          # them as a fresh install would, which is what happened before.
          Dependabot.logger.info(
            "pnpm refused to pin #{indirect.join(', ')} because they are not direct dependencies; " \
            "retrying the update without a version for them"
          )
          @unpinned_dependency_names |= indirect
          run_pnpm_update_specs(
            deps.map { |d| indirect.include?(d.name) ? d.name : "#{d.name}@#{d.version}" }
          )
        end

        # An update retried without a version resolves whatever a fresh install
        # would, at every depth, which can differ from the version Dependabot
        # selected under its ignore and cooldown rules. A dependent whose range
        # cannot reach the requested version keeps a lower one, which bypasses
        # nothing. Refuse the lockfile unless it holds the requested version and
        # no edge the update moved sits above it, rather than open a pull
        # request that names one version and installs another.
        sig { params(original_content: String, updated_content: String).void }
        def verify_unpinned_updates!(original_content, updated_content)
          unpinned = @unpinned_dependency_names
          return if unpinned.empty?

          resolutions = PnpmResolutions.new(updated_content)
          dependencies.select { |d| unpinned.include?(d.name) }.each do |dep|
            requested = Version.new(dep.version)
            changed = PnpmResolutions.changed_versions(original_content, updated_content, dep.name)
            above = changed.reject { |v| Version.correct?(v) && Version.new(v) <= requested }
            next if above.empty? && resolutions.versions(dep.name).include?(dep.version)

            outcome = if above.empty?
                        "to #{changed.join(', ')} instead of the requested #{dep.version}"
                      else
                        "to #{above.join(', ')}, above the requested #{dep.version}"
                      end
            raise Dependabot::DependencyFileNotResolvable,
                  "pnpm resolved #{dep.name} #{outcome}. It is not a direct dependency, so pnpm " \
                  "updates it to what a fresh install would resolve rather than to the requested version."
          end
        end

        # Dependabot relaxes the repo's own release-age gate to run its commands: strict mode is off for the
        # `--no-save` update, where pnpm then falls back to a version inside the window when no older one satisfies
        # a range, and the lockfile each command loads is trusted, so no later command re-checks what an earlier
        # one (or an earlier update in the same group) added. The repo's own `pnpm install` verifies every entry
        # and rejects such a lockfile, so verify the result the same way and refuse an update that adds an entry
        # the window rejects. Entries the lockfile already held are not the update's doing and do not block it.
        sig do
          params(
            pnpm_lock: Dependabot::DependencyFile,
            updated_content: String,
            updated_pnpm_workspace_content: T.nilable(T::Hash[String, T.nilable(String)])
          ).void
        end
        def verify_release_age_of_added_entries!(pnpm_lock, updated_content, updated_pnpm_workspace_content)
          original_content = pnpm_lock.content.to_s
          return if updated_content == original_content
          return unless repo_release_age_gate_relaxed?

          # Without strict mode an install records the young versions it picks in `minimumReleaseAgeExclude`, but
          # Dependabot returns the workspace files it computed itself, so verify against those, and keep them on
          # disk for the next update in a group.
          workspace = returned_workspace_contents(updated_pnpm_workspace_content)
          workspace.each { |name, content| File.write(name, content) }
          begin
            execute_pnpm_command(release_age_verification_command, nil)
          rescue SharedHelpers::HelperSubprocessFailed => e
            handle_release_age_verification_failure(e, original_content)
          ensure
            # A verification that passes may still rewrite files; the update's result is what was read above.
            File.write(pnpm_lock.name, updated_content)
            workspace.each { |name, content| File.write(name, content) }
          end
        end

        sig do
          params(updated_pnpm_workspace_content: T.nilable(T::Hash[String, T.nilable(String)]))
            .returns(T::Hash[String, String])
        end
        def returned_workspace_contents(updated_pnpm_workspace_content)
          contents = workspace_files.to_h { |file| [file.name, file.content.to_s] }
          updated_pnpm_workspace_content&.each { |name, content| contents[name] = content if content }
          contents
        end

        sig { returns(T::Boolean) }
        def repo_release_age_gate_relaxed?
          return false if security_updates_only?

          configured = pnpm_configured_minimum_release_age
          return false if configured.nil? || configured <= 0
          return false if repo_accepts_young_picks?

          # Older pnpm has no strict toggle, so Dependabot passes no relaxing flags and pnpm applies the gate itself.
          pnpm_supports_minimum_release_age_strict?
        end

        # A repo that turns strict mode off and trusts its lockfile itself lets its own `pnpm update` fall back to a
        # version inside the window and its own install accept it, so the update is not stricter than that.
        sig { returns(T::Boolean) }
        def repo_accepts_young_picks?
          dependency_files.any? do |file|
            next false unless File.basename(file.name) == "pnpm-workspace.yaml"

            settings = T.cast(YAML.safe_load(file.content.to_s, aliases: true), Object)
            next false unless settings.is_a?(Hash)

            T.cast(settings["minimumReleaseAgeStrict"], Object).to_s.match?(/\Afalse\z/i) &&
              T.cast(settings["trustLockfile"], Object).to_s.match?(/\Atrue\z/i)
          end
        end

        # No age override: the repo's own window is the one its install enforces.
        sig { returns(String) }
        def release_age_verification_command
          return "install --lockfile-only" unless pnpm_supports_trust_lockfile?

          "install --lockfile-only #{TRUST_LOCKFILE_OFF}"
        end

        sig { params(error: SharedHelpers::HelperSubprocessFailed, original_content: String).void }
        def handle_release_age_verification_failure(error, original_content)
          message = PnpmErrorMessage.normalize(error.message)
          unless release_age_rejection_possible?(message)
            # The update itself succeeded, so keep the behaviour from before this check existed.
            Dependabot.logger.warn(
              "pnpm could not verify the updated lockfile against the repository's release-age window, " \
              "so it is used as resolved: #{error.message}"
            )
            return
          end

          locked = PnpmResolutions.new(original_content).locked_packages
          rejected = release_age_rejected_entries(message)
          added = rejected.reject { |entry| locked.include?(entry) }
          # pnpm lists at most 20 entries, and an entry Dependabot cannot read may also be one the update added
          return if added.empty? && !message.match?(RELEASE_AGE_ENTRIES_OMITTED) && !unread_entries?(message, rejected)

          raise_release_age_window_violated(added, message)
        end

        # Whether pnpm counts more rejected entries than were read. Only a release-age failure is counted: when several
        # policies fail, pnpm's count includes the entries the other policies rejected.
        sig { params(message: String, rejected: T::Array[String]).returns(T::Boolean) }
        def unread_entries?(message, rejected)
          return false if message.match?(MIXED_POLICY_VERIFICATION_FAILED)

          count = message[RELEASE_AGE_ENTRY_COUNT, 1]
          !count.nil? && rejected.size < count.to_i
        end

        # A listed release-age entry, or a truncated list of entries several policies rejected, where pnpm may have
        # left the release-age ones out.
        sig { params(message: String).returns(T::Boolean) }
        def release_age_rejection_possible?(message)
          return true if message.match?(RELEASE_AGE_VERIFICATION_FAILED)

          message.match?(MIXED_POLICY_VERIFICATION_FAILED) && message.match?(RELEASE_AGE_ENTRIES_OMITTED)
        end

        # Each rejected entry reads `<name>@<version> was published at ...`, or `<name>@<version> could not be checked
        # against minimumReleaseAge (...)`, with a `[<code>]` tag after the version when other policies fail too. Split
        # on the fixed texts rather than scan with a pattern that starts with an unbounded quantifier, which backtracks
        # polynomially on long runs of name characters.
        sig { params(message: String).returns(T::Array[String]) }
        def release_age_rejected_entries(message)
          preceding = message.split(RELEASE_AGE_ENTRY_TEXT)
          preceding.pop
          preceding.filter_map { |text| text.gsub(RELEASE_AGE_VIOLATION_TAG, "").split.last }.uniq
        end

        sig { params(added: T::Array[String], message: String).returns(T.noreturn) }
        def raise_release_age_window_violated(added, message)
          names = dependencies.map(&:name)
          blocked = names & added.map { |entry| entry.rpartition("@").first }
          described = added.empty? ? "(pnpm did not list them all, or some could not be read)" : added.join(", ")

          Dependabot.logger.warn(
            "The update would add versions published inside the repository's release-age window: #{described}. " \
            "It is not possible until they mature: #{message}"
          )
          raise Dependabot::UpdateNotPossible, blocked.empty? ? names : blocked
        end

        sig { params(specs: T::Array[String]).returns(T.nilable(String)) }
        def run_pnpm_update_specs(specs)
          cmd = "update #{specs.join(' ')}  --lockfile-only --no-save -r"
          fingerprint = "update <dependency_updates>  --lockfile-only --no-save -r"
          run_pnpm_command_with_release_age_gate(cmd, fingerprint)
        end

        # `pnpm install` keeps a locked version that the manifest still allows, so a dependency can stay behind the
        # update: with a requirement widened by another alternative (it is only in the manifest after the first
        # update and install), and with a catalog dependency whose range already allows the new version (a catalog
        # update only writes the workspace file). Ask pnpm to move it, with the same recovery as the first update for a
        # dependency that pnpm refuses to pin.
        sig { params(pnpm_lock: Dependabot::DependencyFile, catalog_update: T::Boolean).void }
        def update_again_if_lockfile_behind(pnpm_lock, catalog_update:)
          lockfile_content = File.read(pnpm_lock.name)
          lockfile = parsed_lockfile(lockfile_content)
          behind = dependencies.select do |dep|
            next false unless dep.top_level? && dep.version

            requirements_to_check(dep, catalog_update).any? do |req|
              locked = locked_versions(lockfile, req, dep.name)
              next !lockfile_content.include?("#{dep.name}@#{dep.version}") if locked.empty?

              locked.any? { |version| version != dep.version }
            end
          end
          return if behind.empty?

          run_pnpm_update_packages(behind)
        end

        # The requirements whose dependency may be left at its locked version: the ones widened with another
        # alternative ("^1.0.0 || ^2.0.0"), and, for a catalog update, each one that did not change (another
        # declaration of the dependency can change in the same update). Only requirements from the registry count:
        # a git dependency is locked to a URL, never to the version that is asked for.
        sig do
          params(dep: Dependabot::Dependency, catalog_update: T::Boolean)
            .returns(T::Array[Dependabot::DependencyRequirement])
        end
        def requirements_to_check(dep, catalog_update)
          pairs = dep.requirements.zip(dep.previous_requirements || [])
          unchanged, changed = pairs.partition do |new_req, old_req|
            new_req.requirement_string == old_req&.requirement_string
          end
          widened = changed.map(&:first).select { |req| req.requirement_string&.include?("||") }

          (catalog_update ? widened + unchanged.map(&:first) : widened).select { |req| registry_requirement?(req) }
        end

        sig { params(req: Dependabot::DependencyRequirement).returns(T::Boolean) }
        def registry_requirement?(req)
          !req.requirement_string.nil? && req.source_string("type") != "git"
        end

        sig { params(content: String).returns(T.nilable(T::Hash[String, Object])) }
        def parsed_lockfile(content)
          # pnpm 11+ can write the lockfile as two YAML documents, an environment one and then the project's
          documents = T.cast(YAML.safe_load_stream(content), T::Array[Object])
          parsed = documents.last
          parsed.is_a?(Hash) ? mapping(parsed) : nil
        rescue Psych::Exception
          nil
        end

        sig { params(value: T.nilable(Object)).returns(T::Hash[String, Object]) }
        def mapping(value)
          return {} unless value.is_a?(Hash)

          value.to_h { |key, entry| [T.cast(key, Object).to_s, T.cast(entry, Object)] }
        end

        # The versions a requirement is locked to: for a requirement of the workspace file (a catalog), those of the
        # catalogs with that range, or those of the importers that use the dependency when the lockfile has no such
        # catalog; otherwise the one in the importer of the manifest. Empty when the lockfile does not say.
        sig do
          params(lockfile: T.nilable(T::Hash[String, Object]), req: Dependabot::DependencyRequirement, name: String)
            .returns(T::Array[String])
        end
        def locked_versions(lockfile, req, name)
          return [] unless lockfile

          entries = if File.basename(T.must(req.file)) == PNPMPackageManager::PNPM_WS_YML_FILENAME
                      catalog_entries(lockfile, name, req.requirement_string)
                    else
                      importer_entries(lockfile, name, T.must(req.file))
                    end

          entries.map do |entry|
            locked = entry.is_a?(Hash) ? mapping(entry)["version"] : entry
            locked.to_s.split("(").first.to_s.delete_prefix("/")
          end
        end

        sig do
          params(lockfile: T::Hash[String, Object], name: String, range: T.nilable(String)).returns(T::Array[Object])
        end
        def catalog_entries(lockfile, name, range)
          entries = mapping(lockfile["catalogs"]).values.filter_map { |catalog| mapping(catalog)[name] }
          return importer_entries(lockfile, name, nil) if entries.empty?

          with_range = entries.select { |entry| mapping(entry)["specifier"] == range }
          with_range.empty? ? entries : with_range
        end

        # The entries for a dependency in the importer of a manifest, or in every importer when there is no manifest
        sig { params(lockfile: T::Hash[String, Object], name: String, file_name: T.nilable(String)).returns(T::Array[Object]) }
        def importer_entries(lockfile, name, file_name)
          importers = if lockfile.key?("importers")
                        all = mapping(lockfile["importers"])
                        file_name ? [all[Pathname.new(file_name).dirname.to_s]].compact : all.values
                      else
                        [lockfile]
                      end

          groups = %w(dependencies devDependencies optionalDependencies)
          importers.flat_map do |importer|
            groups.filter_map { |group| mapping(mapping(importer)[group])[name] }.first(1)
          end
        end

        sig { returns(T.nilable(String)) }
        def run_pnpm_install
          # `install --lockfile-only` has no dynamic content, so it needs no
          # fingerprint of its own. Passing nil lets the release-age gate handle
          # fingerprinting only when it appends the (dynamic) minimumReleaseAge.
          run_pnpm_command_with_release_age_gate("install --lockfile-only")
        end

        # Failures that mean the cooldown gate cannot be applied to this repo,
        # rather than that the update is wrong. Each is retried once without the
        # gate so a transitive-cooldown preference never blocks the update.
        #
        # The release-age violation is matched on pnpm's lockfile-verification
        # wording rather than the bare error code, because pnpm raises the same
        # code when a *newly resolved* version is too young. Retrying ungated
        # there would admit the very release the cooldown exists to reject, so
        # only the verification pass over entries already in the lockfile — which
        # Dependabot neither introduced nor can fix — is treated as inapplicable.
        RELEASE_AGE_GATE_INAPPLICABLE = T.let(
          {
            /ERR_PNPM_MISSING_TIME/ =>
              "the registry metadata is missing the \"time\" field",
            /ERR_PNPM_MINIMUM_RELEASE_AGE_VIOLATION[\s\S]*lockfile entries failed verification/ =>
              "the existing lockfile contains entries published inside the cooldown window"
          }.freeze,
          T::Hash[Regexp, String]
        )

        # Security bypass (`=0`) never triggers these, because it disables the age
        # lookup entirely, so it is always re-raised.
        sig { params(cmd: String, fingerprint: T.nilable(String)).returns(T.nilable(String)) }
        def run_pnpm_command_with_release_age_gate(cmd, fingerprint = nil)
          gate = release_age_gate_config
          return run_pnpm_command_under_user_gate(cmd, fingerprint) unless gate

          gate_fingerprint = security_updates_only? ? gate : gate.sub(/(?<=minimum-release-age=)\d+/, "<minutes>")
          gated_fingerprint = "#{fingerprint || cmd} #{gate_fingerprint}"
          begin
            execute_pnpm_command("#{cmd} #{gate}", gated_fingerprint)
          rescue SharedHelpers::HelperSubprocessFailed => e
            raise if security_updates_only?

            _, reason = RELEASE_AGE_GATE_INAPPLICABLE.find { |matcher, _| e.message.match?(matcher) }
            raise unless reason

            Dependabot.logger.warn(
              "pnpm could not apply the cooldown release-age gate because #{reason}; " \
              "retrying without Dependabot's release-age override so the update is not blocked. " \
              "#{fallback_release_age_description(cmd)}"
            )
            # Only the age override is dropped. The repo's own gate applies again,
            # so the command still needs what that gate needs (strict off for
            # `--no-save`), or the retry fails where the first attempt did not.
            run_pnpm_command_under_user_gate(cmd, fingerprint)
          end
        end

        # What still gates transitive dependencies once Dependabot's override is
        # dropped, so the warning does not imply the retry is ungated.
        sig { params(cmd: String).returns(String) }
        def fallback_release_age_description(cmd)
          configured = pnpm_configured_minimum_release_age
          return "pnpm falls back to its own minimumReleaseAge default." if configured.nil?

          description = "pnpm falls back to the repo's own minimumReleaseAge (#{configured} minutes)"
          return "#{description}." unless strict_release_age_off_for_no_save?(cmd)

          "#{description}, with strict mode kept off because pnpm refuses to combine it with --no-save."
        end

        # Runs `cmd` with no Dependabot age override, so the repo's own
        # `minimumReleaseAge` (if any) is the gate. That window is left as the user
        # wrote it; only the two things that would stop every update are adjusted.
        sig { params(cmd: String, fingerprint: T.nilable(String)).returns(T.nilable(String)) }
        def run_pnpm_command_under_user_gate(cmd, fingerprint)
          args = user_release_age_gate_args(cmd)
          return execute_pnpm_command(cmd, fingerprint) unless args

          execute_pnpm_command("#{cmd} #{args}", "#{fingerprint || cmd} #{args}")
        end

        # - Strict mode is turned off, but only for the `--no-save` update: since
        #   pnpm 12.3 an explicit `minimumReleaseAge` makes the gate strict by
        #   default, and strict mode refuses `--no-save` outright
        #   (ERR_PNPM_STRICT_MIN_RELEASE_AGE_REQUIRES_SAVE). Older pnpm refuses once
        #   a resolved version is inside the window. `install` and `audit` have no
        #   such conflict and keep whatever strictness the repo configured. Without
        #   strict mode pnpm falls back to a version inside the window, so the result
        #   is verified afterwards (see `verify_release_age_of_added_entries!`).
        # - The existing lockfile is trusted under the same rule as for the cooldown
        #   override (see `trust_existing_lockfile?`), so an entry a human committed
        #   inside the repo's window does not fail every command.
        sig { params(cmd: String).returns(T.nilable(String)) }
        def user_release_age_gate_args(cmd)
          return nil if pnpm_configured_minimum_release_age.nil?

          args = []
          args << STRICT_RELEASE_AGE_OFF if strict_release_age_off_for_no_save?(cmd)
          args << TRUST_LOCKFILE_ON if trust_existing_lockfile?
          args.empty? ? nil : args.join(" ")
        end

        sig { params(cmd: String).returns(T::Boolean) }
        def strict_release_age_off_for_no_save?(cmd)
          return false unless cmd.include?("--no-save")
          return false if pnpm_configured_minimum_release_age.nil?
          return false unless pnpm_supports_minimum_release_age_strict?

          log_strict_release_age_override
          true
        end

        # A repo that sets `minimumReleaseAgeStrict: true` chose it deliberately, so
        # say once why it does not hold for Dependabot's commands.
        sig { void }
        def log_strict_release_age_override
          return if @strict_release_age_override_logged

          @strict_release_age_override_logged = T.let(true, T.nilable(T::Boolean))
          return unless repo_enables_strict_release_age?

          Dependabot.logger.info(
            "pnpm-workspace.yaml sets minimumReleaseAgeStrict: true, but strict mode needs an interactive " \
            "approval that pnpm refuses to combine with the `--no-save` update Dependabot runs, so " \
            "Dependabot passes minimum-release-age-strict=false for its release-age handling. " \
            "The updated lockfile is then verified against the minimumReleaseAge window, and an update that " \
            "would add a version inside it is not made."
          )
        end

        sig { returns(T::Boolean) }
        def repo_enables_strict_release_age?
          dependency_files.any? do |file|
            File.basename(file.name) == "pnpm-workspace.yaml" &&
              yaml_boolean_setting(file.content.to_s, "minimumReleaseAgeStrict", ":") == true
          end
        end

        sig { params(cmd: String, fingerprint: T.nilable(String)).returns(T.nilable(String)) }
        def execute_pnpm_command(cmd, fingerprint)
          if fingerprint
            Helpers.run_pnpm_command(cmd, fingerprint: fingerprint)
          else
            Helpers.run_pnpm_command(cmd)
          end
        end

        # Returns the pnpm `--config.minimum-release-age` arguments to apply, or nil.
        # Security updates disable the gate (`=0`); regular updates apply the
        # dependabot.yml cooldown floor (in minutes). `minimumReleaseAge` was added
        # in pnpm 10.16, so older pnpm silently ignores it — rather than give a
        # false guarantee we skip the gate (and warn) when the running pnpm is too
        # old to enforce it.
        sig { returns(T.nilable(String)) }
        def release_age_gate_config
          raise_if_cooldown_cannot_be_applied!

          if !security_updates_only? && @release_age_days&.positive? && !pnpm_supports_minimum_release_age?
            Dependabot.logger.warn(
              "pnpm #{pnpm_version || '(unknown version)'} does not support minimumReleaseAge " \
              "(added in pnpm 10.16); the release-age cooldown cannot be enforced for transitive " \
              "dependencies on this pnpm version."
            )
            return nil
          end

          minutes = effective_release_age_minutes
          return nil if minutes.nil?

          # Security updates pass minimumReleaseAge=0 unconditionally: older pnpm
          # ignores it, and a transient version-probe failure must not leave a native
          # gate active and block the fix.
          return minimum_release_age_gate_args(minutes) if security_updates_only?

          minimum_release_age_gate_args(minutes)
        end

        # A cooldown that Dependabot cannot pass to pnpm must not be dropped silently. A pnpm version that is
        # unreadable even after a retry is not the same as one that is too old to have the setting (that case
        # is logged and carries on), so stop rather than propose versions the cooldown would hold back.
        sig { void }
        def raise_if_cooldown_cannot_be_applied!
          return if security_updates_only? || !@release_age_days&.positive?
          return unless pnpm_version.nil?

          # Probe again, for the cause: a failed command raises its own error, which is what the user needs to see
          # (a download that failed is not a misconfiguration). A version that comes back this time is used.
          @pnpm_version = Helpers.pnpm_version!
        rescue ArgumentError => e
          raise Dependabot::MisconfiguredTooling.new(
            "pnpm",
            "`pnpm -v` did not print a version Dependabot could read (#{e.message}), so the cooldown cannot be " \
            "applied to the dependencies pnpm resolves."
          )
        end

        # The pnpm `minimumReleaseAge` value (in minutes) to enforce for this
        # update, independent of the pnpm version: 0 to bypass the gate for
        # security fixes (which must not be blocked by a release-age gate the user
        # configured for regular updates), the dependabot.yml cooldown floor for
        # regular updates, or nil when no gate applies.
        #
        # When the repo also sets an explicit `minimumReleaseAge` in
        # pnpm-workspace.yaml (or `.npmrc`), the longest release-age wins: the
        # cooldown floor is only injected when it exceeds the user's configured
        # value, otherwise the user's (equal or longer) gate is left untouched so
        # neither policy is silently weakened (dependabot/dependabot-core#13165).
        sig { returns(T.nilable(Integer)) }
        def effective_release_age_minutes
          return 0 if security_updates_only?

          cooldown_minutes = @release_age_days && (@release_age_days * Helpers::MINUTES_PER_DAY)
          Helpers.higher_release_age_gate(cooldown_minutes, pnpm_configured_minimum_release_age)
        end

        # Builds the pnpm `--config.minimum-release-age` args for `minutes`, adding
        # the strict toggle only when appropriate (see `disable_strict_release_age?`)
        # and trusting the existing lockfile where that is safe (see
        # `trust_existing_lockfile?`).
        sig { params(minutes: Integer).returns(String) }
        def minimum_release_age_gate_args(minutes)
          args = "--config.minimum-release-age=#{minutes}"
          if disable_strict_release_age?
            log_strict_release_age_override unless security_updates_only?
            args += " #{STRICT_RELEASE_AGE_OFF}"
          end
          args += " #{TRUST_LOCKFILE_ON}" if trust_existing_lockfile?
          args
        end

        # pnpm re-applies the gate to every entry already in the lockfile, so a
        # version a human committed inside the cooldown window fails the whole
        # command even though Dependabot neither introduced it nor can fix it
        # (dependabot/dependabot-core#15937). Trusting the lockfile keeps the
        # cooldown enforced for the versions pnpm resolves now, rather than dropping
        # it wholesale, so an update is still delivered under the gate. pnpm trusts
        # whatever lockfile a command loads, including entries an earlier command in
        # the same update added, so under the repo's own gate the result is verified
        # afterwards (see `verify_release_age_of_added_entries!`).
        #
        # It is skipped when the repo states its own lockfile-verification policy:
        # `trustLockfile` is the user's to set, and `trustPolicy` re-verification of
        # loaded entries is an independent supply-chain control that this must not
        # silently disable. Those repos fall back to the ungated retry.
        #
        # Memoized so the decision is logged once per update, not per command.
        sig { returns(T::Boolean) }
        def trust_existing_lockfile?
          @trust_existing_lockfile = compute_trust_existing_lockfile? if @trust_existing_lockfile.nil?
          @trust_existing_lockfile
        end

        sig { returns(T::Boolean) }
        def compute_trust_existing_lockfile?
          return false if security_updates_only?
          return false unless pnpm_supports_trust_lockfile?

          configured = configured_lockfile_verification_settings
          unless configured.empty?
            Dependabot.logger.info(
              "pnpm-workspace.yaml sets #{configured.join(', ')}, so Dependabot will not pass " \
              "trustLockfile; entries already in the lockfile are still verified against the " \
              "cooldown window, and a violation there falls back to an ungated retry."
            )
            return false
          end

          true
        end

        # pnpm defaults `minimumReleaseAgeStrict` to *on* when `minimumReleaseAge`
        # is set via the CLI, which fails resolution when no version satisfies the
        # window and is incompatible with the `--no-save` update command. We
        # disable strict for Dependabot's CLI override on pnpm >= 11.0, where the
        # toggle exists. Equal-or-longer native gates get no age override; see
        # `user_release_age_gate_args` for what they do get.
        sig { returns(T::Boolean) }
        def disable_strict_release_age?
          pnpm_supports_minimum_release_age_strict?
        end

        # The concrete pnpm version that will run, memoized (including a nil result)
        # so the version subprocess runs at most once per update.
        sig { returns(T.nilable(Dependabot::Version)) }
        def pnpm_version
          return @pnpm_version if defined?(@pnpm_version)

          @pnpm_version = T.let(Helpers.pnpm_version, T.nilable(Dependabot::Version))
        end

        sig { returns(T::Boolean) }
        def pnpm_supports_minimum_release_age?
          version = pnpm_version
          return false if version.nil? || version < Version.new(PNPM_MINIMUM_RELEASE_AGE_VERSION)

          if pnpm_shared_workspace_lockfile_disabled? &&
             version < Version.new(PNPM_WORKSPACE_RELEASE_AGE_FIX_VERSION)
            Dependabot.logger.warn(
              "pnpm #{version} ignores minimumReleaseAge when shared-workspace-lockfile is disabled " \
              "(pnpm/pnpm#10008); the release-age cooldown cannot be enforced. Upgrade to pnpm 11+."
            )
            return false
          end

          true
        end

        sig { returns(T::Boolean) }
        def pnpm_supports_minimum_release_age_strict?
          version = pnpm_version
          !version.nil? && version >= Version.new(PNPM_MINIMUM_RELEASE_AGE_STRICT_VERSION)
        end

        sig { returns(T::Boolean) }
        def pnpm_supports_trust_lockfile?
          version = pnpm_version
          !version.nil? && version >= Version.new(PNPM_TRUST_LOCKFILE_VERSION)
        end

        # The lockfile-verification settings the repo states for itself, via
        # pnpm-workspace.yaml. Named rather than boolean so the log can say which
        # setting held `trustLockfile` back.
        sig { returns(T::Array[String]) }
        def configured_lockfile_verification_settings
          dependency_files.flat_map do |file|
            next [] unless File.basename(file.name) == "pnpm-workspace.yaml"

            workspace_setting_names(file.content.to_s) & LOCKFILE_VERIFICATION_SETTINGS
          end.uniq
        end

        # Top-level keys of a pnpm-workspace.yaml. Parsed as YAML rather than
        # matched per line so flow-style mappings (`{ trustPolicy: no-downgrade }`)
        # are seen.
        sig { params(content: String).returns(T::Array[String]) }
        def workspace_setting_names(content)
          parsed = T.cast(YAML.safe_load(content, aliases: true), Object)
          return [] unless parsed.is_a?(Hash)

          parsed.keys.map { |key| T.cast(key, Object).to_s }
        end

        # pnpm 10.x ignores `minimumReleaseAge` when `shared-workspace-lockfile` is
        # disabled (pnpm/pnpm#10008), so the cooldown cannot be enforced there.
        sig { returns(T::Boolean) }
        def pnpm_shared_workspace_lockfile_disabled?
          dependency_files.any? do |file|
            case File.basename(file.name)
            when "pnpm-workspace.yaml"
              yaml_boolean_setting(file.content.to_s, "shared-workspace-lockfile", ":") == false
            when ".npmrc"
              yaml_boolean_setting(file.content.to_s, "shared-workspace-lockfile", "=") == false
            else
              false
            end
          end
        end

        # Reads a YAML/INI boolean `key`, returning true/false, or nil when absent or
        # non-boolean. Handles optionally quoted keys/values (`"key": True`), boolean
        # casing, and trailing comments so a valid native setting is never misread.
        # The last occurrence wins, matching how pnpm/INI resolve a repeated key.
        sig { params(content: String, key: String, separator: String).returns(T.nilable(T::Boolean)) }
        def yaml_boolean_setting(content, key, separator)
          quoted_key = /["']?#{Regexp.escape(key)}["']?/
          presence = /^\s*#{quoted_key}\s*#{Regexp.escape(separator)}/
          last_line = content.lines.reverse_each.find { |line| line.match?(presence) }
          return unless last_line

          # npmrc/INI treats both `#` and `;` as comment delimiters; YAML uses `#`.
          comment_chars = separator == "=" ? "#;" : "#"
          match = last_line.match(
            /^\s*#{quoted_key}\s*#{Regexp.escape(separator)}\s*["']?(\w+)["']?\s*(?:[#{comment_chars}].*)?$/
          )
          return unless match

          case T.must(match[1]).downcase
          when "true" then true
          when "false" then false
          end
        end

        # The largest `minimumReleaseAge` (in minutes) the repo configures for pnpm,
        # read from pnpm-workspace.yaml (`minimumReleaseAge:`) or `.npmrc`
        # (`minimum-release-age=`), or nil when unset. A value we cannot parse as a
        # bare integer is reported as Float::INFINITY so an explicit-but-non-numeric
        # user gate is never overridden by the cooldown floor.
        sig { returns(T.nilable(T.any(Integer, Float))) }
        def pnpm_configured_minimum_release_age
          settings = [
            Helpers::ReleaseAgeGateSetting.new(
              filename: "pnpm-workspace.yaml", key: "minimumReleaseAge", separator: ":"
            )
          ]
          # pnpm 11+ ignores non-registry settings in .npmrc, so a .npmrc
          # `minimum-release-age` is only an effective user gate on pnpm 10.x.
          # Counting it on pnpm 11 would wrongly suppress the cooldown CLI override
          # while pnpm resolves with no age gate.
          if pnpm_reads_npmrc_release_age?
            settings << Helpers::ReleaseAgeGateSetting.new(
              filename: ".npmrc", key: "minimum-release-age", separator: "="
            )
          end

          Helpers.max_configured_release_age(dependency_files, settings)
        end

        sig { returns(T::Boolean) }
        def pnpm_reads_npmrc_release_age?
          version = pnpm_version
          !version.nil? && version < Version.new(PNPM_NPMRC_RELEASE_AGE_DROPPED_VERSION)
        end

        # Tries a deep `pnpm update <dep>` (see NativeHelpers::PNPM_DEEP_UPDATE_DEPTH) for each dependency as a
        # first-tier fallback when the regular update is a no-op (typically
        # transitive deps not listed in any package.json), without relying on
        # audit fixes that may modify manifests on older pnpm versions. It is
        # routed through the release-age gate so the fallback cannot bypass the
        # transitive dependency cooldown.
        sig { void }
        def run_pnpm_deep_update_fallback
          recursive = workspace_files.any?
          dependencies.each do |dep|
            cmd, fingerprint = NativeHelpers.pnpm_deep_update_command(dep.name, recursive: recursive)
            run_pnpm_command_with_release_age_gate(cmd, fingerprint)
            dep.metadata[:deep_update_used] = true
          end
        rescue SharedHelpers::HelperSubprocessFailed
          Dependabot.logger.info(
            "pnpm deep update failed or partially fixed — continuing with any changes made"
          )
        end

        # Runs the version-compatible `pnpm audit --fix` strategy when the primary update is a no-op.
        # pnpm 11 updates the lockfile directly, while older versions may add
        # `overrides` to package.json. Since only lockfile content can be returned,
        # revert any manifest and lockfile changes so the operation remains consistent.
        sig { params(pnpm_lock: Dependabot::DependencyFile, original_content: String).void }
        def run_pnpm_audit_fix_fallback(pnpm_lock, original_content)
          package_json_snapshots = Dir.glob("**/package.json").to_h { |f| [f, File.read(f)] }

          begin
            cmd, fingerprint = NativeHelpers.pnpm_audit_fix_command
            run_pnpm_command_with_release_age_gate(cmd, fingerprint)
            run_pnpm_install

            manifest_changed = package_json_snapshots.any? { |f, c| File.read(f) != c }
            if manifest_changed
              Dependabot.logger.info(
                "pnpm audit --fix modified package.json (overrides) — reverting fallback"
              )
              package_json_snapshots.each { |f, c| File.write(f, c) }
              File.write(pnpm_lock.name, original_content)
            else
              dependencies.each { |dep| dep.metadata[:audit_fix_used] = true }
            end
          rescue SharedHelpers::HelperSubprocessFailed
            Dependabot.logger.info(
              "pnpm audit --fix failed or partially fixed — continuing with any changes made"
            )
          end
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def workspace_files
          @workspace_files ||= T.let(
            dependency_files.select { |f| f.name.end_with?("pnpm-workspace.yaml") },
            T.nilable(T::Array[Dependabot::DependencyFile])
          )
        end

        sig { params(lockfile: Dependabot::DependencyFile).returns(T::Array[Dependabot::Dependency]) }
        def lockfile_dependencies(lockfile)
          @lockfile_dependencies ||= T.let({}, T.nilable(T::Hash[String, T::Array[Dependabot::Dependency]]))
          @lockfile_dependencies[lockfile.name] ||=
            NpmAndYarn::FileParser.new(
              dependency_files: [lockfile, *package_files, *workspace_files],
              source: nil,
              credentials: credentials
            ).parse
        end

        # rubocop:disable Metrics/AbcSize
        # rubocop:disable Metrics/PerceivedComplexity
        # rubocop:disable Metrics/MethodLength
        # rubocop:disable Metrics/CyclomaticComplexity
        sig do
          params(
            error: SharedHelpers::HelperSubprocessFailed,
            pnpm_lock: Dependabot::DependencyFile
          )
            .returns(T.noreturn)
        end
        def handle_pnpm_lock_updater_error(error, pnpm_lock)
          error_message = PnpmErrorMessage.normalize(error.message)

          if error_message.include?(IRRESOLVABLE_PACKAGE) || error_message.include?(INVALID_REQUIREMENT)
            raise_resolvability_error(error_message, pnpm_lock)
          end

          if error_message.match?(UNREACHABLE_GIT)
            url = error_message.match(UNREACHABLE_GIT)&.named_captures&.fetch("url")&.gsub("git+ssh://git@", "https://")&.delete_suffix(".git")

            raise Dependabot::GitDependenciesNotReachable, T.must(url)
          end

          if error_message.match?(ERR_PNPM_GIT_RESOLVE_FAILED) &&
             (match = error_message.match(GIT_RESOLVE_FAILED_SPECIFIER))
            raise Dependabot::GitDependenciesNotReachable, git_dependency_url(T.must(match[:specifier]))
          end

          if error_message.match?(UNREACHABLE_GIT_V8)
            url = error_message.match(UNREACHABLE_GIT_V8)&.named_captures&.fetch("url")&.gsub("codeload.", "")

            raise Dependabot::GitDependenciesNotReachable, T.must(url)
          end

          [FORBIDDEN_PACKAGE, MISSING_PACKAGE, UNAUTHORIZED_PACKAGE, ERR_PNPM_FETCH_401,
           ERR_PNPM_FETCH_403, ERR_PNPM_FETCH_404, ERR_PNPM_FETCH_500, ERR_PNPM_FETCH_502, ERR_PNPM_FETCH_503]
            .each do |regexp|
            next unless error_message.match?(regexp)

            dependency_url = T.must(error_message.match(regexp)&.named_captures&.[]("dependency_url"))
            raise_package_access_error(error_message, dependency_url, pnpm_lock)
          end

          raise_release_age_not_met_error(error_message) if error_message.match?(ERR_PNPM_RELEASE_AGE_NOT_MET)

          # TO-DO : subclassifcation of ERR_PNPM_TARBALL_INTEGRITY errors
          if error_message.match?(ERR_PNPM_TARBALL_INTEGRITY)
            dependency_names = dependencies.map(&:name).join(", ")
            msg = "Error (ERR_PNPM_TARBALL_INTEGRITY) while resolving \"#{dependency_names}\"."
            Dependabot.logger.warn(error_message)
            raise Dependabot::DependencyFileNotResolvable, msg
          end

          # TO-DO : investigate "packageManager" allowed regex
          if error_message.match?(INVALID_PACKAGE_SPEC)
            dependency_names = dependencies.map(&:name).join(", ")
            msg = "Invalid package manager specification in package.json while resolving \"#{dependency_names}\"."
            raise Dependabot::DependencyFileNotResolvable, msg
          end

          if error_message.match?(ERR_PNPM_META_FETCH_FAIL)
            msg = error_message.split(ERR_PNPM_META_FETCH_FAIL).last
            raise Dependabot::DependencyFileNotResolvable, msg
          end

          if error_message.match?(ERR_PNPM_WORKSPACE_PKG_NOT_FOUND)
            dependency_names = dependencies.map(&:name).join(", ")
            msg = "No package named \"#{dependency_names}\" present in workspace."
            Dependabot.logger.warn(error_message)
            raise Dependabot::DependencyFileNotResolvable, msg
          end

          if error_message.match?(ERR_PNPM_UNRECOGNIZED_WORKSPACE_SETTINGS)
            Dependabot.logger.warn(error_message)
            raise Dependabot::DependencyFileNotResolvable, unrecognized_workspace_settings_message(error_message)
          end

          if (match = error_message.match(INCOMPATIBLE_LOCKFILE_VERSION))
            Dependabot.logger.warn(error_message)
            raise Dependabot::DependencyFileNotSupported,
                  "#{pnpm_lock.path} has lockfileVersion #{match[:found]}, but the pnpm version Dependabot runs " \
                  "only supports lockfileVersion #{match[:supported]}."
          end

          if error_message.match?(ERR_PNPM_BROKEN_METADATA_JSON)
            msg = "Error (ERR_PNPM_BROKEN_METADATA_JSON) while resolving \"pnpm-lock.yaml\" file."
            Dependabot.logger.warn(error_message)
            raise Dependabot::DependencyFileNotResolvable, msg
          end

          if error_message.match?(ERR_PNPM_LINKED_PKG_DIR_NOT_FOUND)
            dir = error_message.match(ERR_PNPM_LINKED_PKG_DIR_NOT_FOUND)&.named_captures&.fetch("dir")
            msg = "Could not find linked package installation directory \"#{dir&.split('/')&.last}\""
            raise Dependabot::DependencyFileNotResolvable, msg
          end

          if error_message.match?(ERR_PNPM_INVALID_PACKAGE_JSON) || error_message.match?(ERR_PNPM_UNEXPECTED_STORE)
            msg = "Error while resolving package.json."
            Dependabot.logger.warn(error_message)
            raise Dependabot::DependencyFileNotResolvable, msg
          end

          if (match = error_message.match(ERR_PNPM_INVALID_DEPENDENCY_NAME))
            invalid_dep = match.named_captures["dep"]
            Dependabot.logger.warn(error_message)
            raise Dependabot::DependencyNotFound, T.must(invalid_dep)
          end

          [ERR_PNPM_UNEXPECTED_PKG_CONTENT_IN_STORE, ERR_PNPM_OUTDATED_LOCKFILE]
            .each do |regexp|
            next unless error_message.match?(regexp)

            error_msg = T.let("Error while resolving pnpm-lock.yaml file.", String)

            Dependabot.logger.warn(error_message)
            raise Dependabot::DependencyFileNotResolvable, error_msg
          end

          if error_message.match?(ERR_PNPM_PEER_DEP_ISSUES)
            msg = "Missing or invalid configuration while installing peer dependencies."
            Dependabot.logger.warn(error_message)
            raise Dependabot::DependencyFileNotResolvable, msg
          end

          raise_patch_dependency_error(error_message) if error_message.match?(ERR_PNPM_PATCH_NOT_APPLIED)
          raise_unused_patch_error(error_message) if error_message.match?(ERR_PNPM_UNUSED_PATCH)
          raise_unsupported_engine_error(error_message, pnpm_lock) if error_message.match?(ERR_PNPM_UNSUPPORTED_ENGINE)

          if error_message.match?(ERR_INVALID_THIS) && error_message.match?(URL_SEARCH_PARAMS)
            msg = "Error while resolving dependencies."
            Dependabot.logger.warn(error_message)
            raise Dependabot::DependencyFileNotResolvable, msg
          end

          if error_message.match?(ERR_PNPM_UNSUPPORTED_PLATFORM)
            raise_unsupported_platform_error(error_message, pnpm_lock)
          end

          if error_message.match?(ERR_PNPM_TRUST_DOWNGRADE)
            dep = error_message.match(TRUST_DOWNGRADE_PACKAGE)&.named_captures&.fetch("dep", nil)
            dep_info = dep ? " for \"#{dep}\"" : ""
            msg = "pnpm trust downgrade detected#{dep_info}. " \
                  "A previously published version had provenance attestation, but the target version does not."
            Dependabot.logger.warn(error_message)
            raise Dependabot::InconsistentRegistryResponse, msg
          end

          error_handler.handle_pnpm_error(error)

          raise
        end
        # rubocop:enable Metrics/AbcSize
        # rubocop:enable Metrics/PerceivedComplexity
        # rubocop:enable Metrics/MethodLength
        # rubocop:enable Metrics/CyclomaticComplexity

        # The update is not possible because pnpm would have to pick a version inside the release-age window. The
        # package pnpm rejects is often a transitive dependency, or one that is not in this update, so the error
        # names the dependencies of the update it rejected when it is one of them, and all of them otherwise. The
        # rejected package is in the log either way.
        sig { params(error_message: String).returns(T.noreturn) }
        def raise_release_age_not_met_error(error_message)
          rejected = error_message.scan(RELEASE_AGE_REJECTED_PACKAGE).flatten.compact.uniq
          names = dependencies.map(&:name)
          blocked = names & rejected

          Dependabot.logger.warn(
            "pnpm found no version old enough for the release-age window (rejected: #{rejected.join(', ')}), " \
            "so the update is not possible: #{error_message}"
          )
          raise Dependabot::UpdateNotPossible, blocked.empty? ? names : blocked
        end

        # The repository URL for a git dependency's specifier, which can be `github:owner/repo#ref`, `owner/repo`,
        # or an ssh or https URL.
        sig { params(specifier: String).returns(String) }
        def git_dependency_url(specifier)
          source = specifier.sub(/#.*\z/m, "")

          case source
          when %r{\Agithub:(?<repo>[^/]+/[^/]+)\z}, %r{\A(?<repo>[\w.-]+/[\w.-]+)\z}
            "https://github.com/#{T.must(Regexp.last_match)[:repo]}".delete_suffix(".git")
          else
            # ssh URLs and scp-style `git@host:owner/repo` specifiers separate the host from the path with ":" or "/"
            source.delete_prefix("git+")
                  .sub(%r{\A(?:ssh://)?git@(?<host>[^:/]+)[:/]}, 'https://\k<host>/')
                  .delete_suffix(".git")
          end
        end

        # pnpm 7 and 8 enforce `engines.pnpm`. When Dependabot ran one of them because that is the pnpm that wrote
        # the lockfile (see Helpers.matching_pnpm_major_for_files), the repository asks for a newer pnpm than the one
        # that can read its lockfile, and no pnpm Dependabot runs satisfies both.
        sig do
          params(
            match_pkg_mgr: T.nilable(MatchData),
            match_version: T.nilable(MatchData),
            pnpm_lock: Dependabot::DependencyFile
          ).void
        end
        def raise_old_lockfile_engine_conflict(match_pkg_mgr, match_version, pnpm_lock)
          # The same error code is used when only the Node version is refused (`Your Node version is incompatible`)
          return unless match_pkg_mgr && match_pkg_mgr[:pkg_mgr] == PNPMPackageManager::NAME
          return unless match_version && Helpers.matching_pnpm_major_for_files(dependency_files)

          raise Dependabot::DependencyFileNotSupported,
                "package.json requires pnpm #{match_version[:supported_ver]} (engines.pnpm), but " \
                "#{pnpm_lock.path} is lockfileVersion #{Helpers.pnpm_lockfile_version(pnpm_lock)}, which " \
                "Dependabot's default pnpm cannot read. Dependabot ran pnpm #{match_version[:detected_ver]}, the " \
                "version that matches the lockfile, and pnpm refused it because of the engines requirement. " \
                "Regenerate the lockfile with a pnpm version that satisfies the requirement."
        end

        sig { params(error_message: String).returns(String) }
        def unrecognized_workspace_settings_message(error_message)
          settings = error_message.match(UNRECOGNIZED_SETTINGS_LIST)&.[](:settings).to_s
          names = settings.scan(UNRECOGNIZED_SETTING_NAME).flatten
          listed = names.empty? ? "settings" : names.map { |name| "\"#{name}\"" }.join(", ")

          "pnpm-workspace.yaml has #{listed} that this version of pnpm does not recognize. " \
            "Fix the spelling or remove them."
        end

        sig { params(error_message: String, pnpm_lock: Dependabot::DependencyFile).returns(T.noreturn) }
        def raise_resolvability_error(error_message, pnpm_lock)
          dependency_names = dependencies.map(&:name).join(", ")
          msg = "Error whilst updating #{dependency_names} in " \
                "#{pnpm_lock.path}:\n#{error_message}"
          raise Dependabot::DependencyFileNotResolvable, msg
        end

        sig { params(error_message: String).returns(T.noreturn) }
        def raise_patch_dependency_error(error_message)
          dependency_names = dependencies.map(&:name).join(", ")
          msg = "Error while updating \"#{dependency_names}\" in " \
                "update group \"patchedDependencies\"."
          Dependabot.logger.warn(error_message)
          raise Dependabot::DependencyFileNotResolvable, msg
        end

        sig { params(error_message: String).returns(T.noreturn) }
        def raise_unused_patch_error(error_message)
          patches = error_message.match(UNUSED_PATCH_LIST)&.[](:patches).to_s.split(",").map(&:strip).reject(&:empty?)
          dependency_names = dependencies.map(&:name).join(", ")
          unused = patches.empty? ? "its patches" : patches.join(", ")

          Dependabot.logger.warn(error_message)
          raise Dependabot::DependencyFileNotResolvable,
                "Updating \"#{dependency_names}\" leaves #{unused} in \"patchedDependencies\" without a package to " \
                "apply to, because a patch is tied to the exact version it was made for. Update the version in " \
                "\"patchedDependencies\" (and check that the patch still applies), or remove the patch."
        end

        sig do
          params(
            error_message: String,
            pnpm_lock: Dependabot::DependencyFile
          ).returns(T.nilable(T.noreturn))
        end
        def raise_unsupported_engine_error(error_message, pnpm_lock)
          match_pkg_mgr = error_message.match(PACAKGE_MANAGER)
          match_version = error_message.match(VERSION_REQUIREMENT)

          raise_old_lockfile_engine_conflict(match_pkg_mgr, match_version, pnpm_lock)
          raise_wanted_engine_error(error_message)

          unless match_pkg_mgr && match_version &&
                 match_pkg_mgr.named_captures && match_version.named_captures
            return nil
          end

          captures_pkg_mgr = match_pkg_mgr.named_captures
          captures_version = match_version.named_captures

          pkg_mgr = captures_pkg_mgr["pkg_mgr"]
          supported_ver = captures_version["supported_ver"]
          detected_ver = captures_version["detected_ver"]

          if pkg_mgr && supported_ver && detected_ver
            raise Dependabot::ToolVersionNotSupported.new(
              pkg_mgr,
              supported_ver,
              detected_ver
            )
          end

          nil
        end

        # A refused engines.pnpm always fails, while engines.node fails only with engineStrict, so pnpm is reported
        # when both are listed.
        sig { params(error_message: String).void }
        def raise_wanted_engine_error(error_message)
          wanted, current = refused_engines(error_message)
          engine = wanted.key?(PNPMPackageManager::NAME) ? PNPMPackageManager::NAME : wanted.keys.first
          return unless engine

          requirement = T.must(wanted[engine])
          Dependabot.logger.warn(error_message)
          raise_node_version_setting_conflict(requirement, current["node"]) if engine == "node"

          supported = if engine == PNPMPackageManager::NAME
                        PNPMPackageManager::SUPPORTED_VERSIONS.map { |version| "#{version}.*" }.join(", ")
                      else
                        current.fetch(engine, "")
                      end
          raise Dependabot::ToolVersionNotSupported.new(ENGINE_TOOL_NAMES.fetch(engine, engine), requirement, supported)
        end

        # The wanted and current engines on the error line, or empty hashes when there is none
        sig { params(error_message: String).returns([T::Hash[String, String], T::Hash[String, String]]) }
        def refused_engines(error_message)
          line = error_message.each_line.map(&:chomp).find do |text|
            text.start_with?(UNSUPPORTED_ENGINE_LINE) &&
              PROJECT_SUBJECTS.any? { |subject| text.delete_prefix(UNSUPPORTED_ENGINE_LINE).start_with?(subject) }
          end
          current_at = line&.rindex(UNSUPPORTED_ENGINE_CURRENT)
          return [{}, {}] unless line&.end_with?(")") && current_at

          [
            wanted_engines(line, current_at),
            engine_versions(T.must(line[(current_at + UNSUPPORTED_ENGINE_CURRENT.length)...-1]))
          ]
        end

        # The engines after `: wanted: `. A workspace directory can itself contain that text, so the first occurrence
        # followed by the engines object is used.
        sig { params(line: String, current_at: Integer).returns(T::Hash[String, String]) }
        def wanted_engines(line, current_at)
          start = 0
          while (wanted_at = line.index(UNSUPPORTED_ENGINE_WANTED, start)) && wanted_at < current_at
            engines = engine_versions(T.must(line[(wanted_at + UNSUPPORTED_ENGINE_WANTED.length)...current_at]))
            return engines unless engines.empty?

            start = wanted_at + 1
          end
          {}
        end

        # pnpm checks engines.node against a Node.js version the repository configures for it (nodeVersion, or a
        # runtime setting in engines or devEngines), not the one that runs, so the repository's own settings conflict
        sig { params(requirement: String, checked_version: T.nilable(String)).void }
        def raise_node_version_setting_conflict(requirement, checked_version)
          running_version = Helpers.node_version
          return if checked_version.nil? || running_version.nil? || checked_version == running_version

          raise Dependabot::DependencyFileNotResolvable,
                "pnpm checks engines.node (#{requirement}) against Node.js #{checked_version}, the version the " \
                "repository configures for pnpm (for example with nodeVersion or a runtime setting), not the Node.js " \
                "Dependabot runs (#{running_version}), and the requirement does not accept it. Make the configured " \
                "Node.js version and engines.node agree."
        end

        sig { params(text: String).returns(String) }
        def rust_escapes_as_json(text)
          text.gsub(RUST_ESCAPE) do
            escape = T.must(Regexp.last_match(1))
            if escape.start_with?("u{")
              code_point = T.must(escape[2...-1]).to_i(16)
              code_point < 0x20 ? format("\\u%04x", code_point) : [code_point].pack("U")
            elsif escape == "0"
              "\\u0000"
            else
              "\\#{escape}"
            end
          end
        end

        sig { params(json: String).returns(T::Hash[String, String]) }
        def engine_versions(json)
          parsed = T.let(JSON.parse(rust_escapes_as_json(json)), Object)
          versions = T.let({}, T::Hash[String, String])
          return versions unless parsed.is_a?(Hash)

          parsed.each do |raw_name, raw_version|
            name = T.cast(raw_name, Object)
            version = T.cast(raw_version, Object)
            versions[name] = version if name.is_a?(String) && version.is_a?(String)
          end
          versions
        rescue JSON::ParserError
          {}
        end

        sig do
          params(
            error_message: String,
            dependency_url: String,
            pnpm_lock: Dependabot::DependencyFile
          )
            .returns(T.noreturn)
        end
        def raise_package_access_error(error_message, dependency_url, pnpm_lock)
          package_name = RegistryParser.new(
            resolved_url: dependency_url,
            credentials: credentials
          ).dependency_name
          missing_dep = lockfile_dependencies(pnpm_lock)
                        .find { |dep| dep.name == package_name }
          raise DependencyNotFound, package_name unless missing_dep

          reg = Package::RegistryFinder.new(
            dependency: missing_dep,
            credentials: credentials,
            npmrc_file: npmrc_file
          ).registry
          Dependabot.logger.warn("Error while accessing #{reg}. Response (truncated) - #{error_message[0..500]}...")
          raise PrivateSourceAuthenticationFailure, reg
        end

        sig { void }
        def write_final_package_json_files
          package_files.each do |file|
            path = file.name
            FileUtils.mkdir_p(Pathname.new(path).dirname)
            File.write(path, updated_package_json_content(file))
          end
        end

        sig do
          params(
            error_message: String,
            _pnpm_lock: Dependabot::DependencyFile
          )
            .returns(T.nilable(T.noreturn))
        end
        def raise_unsupported_platform_error(error_message, _pnpm_lock)
          match_dep = error_message.match(PLATFORM_PACAKGE_DEP)
          match_version = error_message.match(PLATFORM_VERSION_REQUIREMENT)

          unless match_dep && match_version &&
                 match_dep.named_captures && match_version.named_captures
            return nil
          end

          captures_version = match_version.named_captures

          supported_ver = captures_version["supported_ver"]
          detected_ver = captures_version["detected_ver"]

          if supported_ver && detected_ver
            supported_version = sanitize_message(supported_ver)
            detected_version = sanitize_message(detected_ver)

            Dependabot.logger.warn(error_message)
            raise Dependabot::ToolVersionNotSupported.new(
              PLATFORM_PACAKGE_MANAGER,
              supported_version,
              detected_version
            )
          end

          nil
        end

        sig { params(pnpm_lock: Dependabot::DependencyFile).returns(String) }
        def npmrc_content(pnpm_lock)
          NpmrcBuilder.new(
            credentials: credentials,
            dependency_files: dependency_files,
            dependencies: lockfile_dependencies(pnpm_lock)
          ).npmrc_content
        end

        sig { params(file: Dependabot::DependencyFile).returns(String) }
        def updated_package_json_content(file)
          @updated_package_json_content ||= T.let({}, T.nilable(T::Hash[String, String]))
          @updated_package_json_content[file.name] ||=
            T.must(
              PackageJsonUpdater.new(
                package_json: file,
                dependencies: dependencies
              ).updated_package_json.content
            )
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def package_files
          @package_files ||= T.let(
            dependency_files.select { |f| f.name.end_with?("package.json") },
            T.nilable(T::Array[Dependabot::DependencyFile])
          )
        end

        sig { returns(String) }
        def base_dir
          T.must(dependency_files.first).directory
        end

        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def npmrc_file
          dependency_files.find { |f| f.name == ".npmrc" }
        end

        sig { params(message: String).returns(String) }
        def sanitize_message(message)
          message.gsub(/"|\[|\]|\}|\{/, "")
        end
      end
    end
    # rubocop:enable Metrics/ClassLength

    class PnpmErrorHandler
      extend T::Sig

      # remote connection closed
      ECONNRESET_ERROR = /ECONNRESET/

      # socket hang up error code
      SOCKET_HANG_UP = /socket hang up/

      # ERR_PNPM_CATALOG_ENTRY_NOT_FOUND_FOR_SPEC error
      ERR_PNPM_CATALOG_ENTRY_NOT_FOUND_FOR_SPEC = /ERR_PNPM_CATALOG_ENTRY_NOT_FOUND_FOR_SPEC/

      # duplicate package error code
      DUPLICATE_PACKAGE = /Found duplicates/

      ERR_PNPM_NO_VERSIONS = /ERR_PNPM_NO_VERSIONS/

      # pnpm 10 prints a code between thin spaces, pnpm 11 in brackets and pnpm 12 as `Error: <code>`, so each code is
      # matched anywhere in the message and the details are read with patterns that allow any Unicode whitespace.
      # A warning line such as `[WARN] Unsupported engine` can precede an unrelated failure and is never matched.

      # A tarball dependency whose lockfile entry has no integrity hash cannot be verified, so pnpm refuses it
      ERR_PNPM_MISSING_TARBALL_INTEGRITY = /ERR_PNPM_MISSING_TARBALL_INTEGRITY/
      MISSING_INTEGRITY_PACKAGE = /Cannot install package "(?<spec>[^"]+)"/

      # The repository pins a Node.js version that is not the one Dependabot runs
      ERR_PNPM_BAD_RUNTIME_VERSION = /ERR_PNPM_BAD_RUNTIME_VERSION/
      RUNTIME_VERSION_REQUIREMENT =
        /This project requires Node\.js (?<required>.+?)\. Your current Node\.js is (?<current>\S+)/
      RUNTIME_TOOL_NAME = "Node"

      # pnpm-workspace.yaml is not a valid workspace definition, for example when `packages` is missing or empty
      ERR_PNPM_INVALID_WORKSPACE_CONFIGURATION = /ERR_PNPM_INVALID_WORKSPACE_CONFIGURATION/
      WORKSPACE_CONFIGURATION_REASON =
        /ERR_PNPM_INVALID_WORKSPACE_CONFIGURATION\]?[[:space:]]*(?<reason>[^\n]+)/
      PNPM_LOCKFILE_NAME = "pnpm-lock.yaml"
      PNPM_WORKSPACE_FILE_NAME = "pnpm-workspace.yaml"

      # Initializes the YarnErrorHandler with dependencies and dependency files
      sig do
        params(
          dependencies: T::Array[Dependabot::Dependency],
          dependency_files: T::Array[Dependabot::DependencyFile]
        )
          .void
      end
      def initialize(dependencies:, dependency_files:)
        @dependencies = dependencies
        @dependency_files = dependency_files
      end

      private

      sig { returns(T::Array[Dependabot::Dependency]) }
      attr_reader :dependencies

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      attr_reader :dependency_files

      public

      # Handles errors with specific to yarn error codes
      sig { params(error: SharedHelpers::HelperSubprocessFailed).void }
      def handle_pnpm_error(error)
        message = PnpmErrorMessage.normalize(error.message)

        raise_missing_tarball_integrity(message) if message.match?(ERR_PNPM_MISSING_TARBALL_INTEGRITY)
        raise_bad_runtime_version(message) if message.match?(ERR_PNPM_BAD_RUNTIME_VERSION)
        raise_invalid_workspace_configuration(message) if message.match?(ERR_PNPM_INVALID_WORKSPACE_CONFIGURATION)

        if message.match?(DUPLICATE_PACKAGE) || message.match?(ERR_PNPM_NO_VERSIONS) ||
           message.match?(ERR_PNPM_CATALOG_ENTRY_NOT_FOUND_FOR_SPEC)

          raise DependencyFileNotResolvable, "Error resolving dependency"
        end

        ## Clean error message from ANSI escape codes
        return unless message.match?(ECONNRESET_ERROR) || message.match?(SOCKET_HANG_UP)

        raise InconsistentRegistryResponse, "Inconsistent registry response while resolving dependency"
      end

      private

      # pnpm refuses the install and the repository has to supply the missing integrity hash. Verification must stay
      # on, so the lockfile is never regenerated or relaxed here.
      sig { params(message: String).returns(T.noreturn) }
      def raise_missing_tarball_integrity(message)
        spec = message.match(MISSING_INTEGRITY_PACKAGE)&.[](:spec)
        # A scoped package name starts with "@", so the source follows the first "@" that has a character before it
        name, source = spec&.split(/(?<=.)@/, 2)
        entry = name ? "its entry for #{name}#{" (#{source})" if source}" : "a tarball dependency"

        Dependabot.logger.warn(message)
        raise DependencyFileNotResolvable,
              "#{path_of(PNPM_LOCKFILE_NAME)} cannot be used because #{entry} has no integrity hash, " \
              "so pnpm cannot verify the downloaded tarball."
      end

      sig { params(message: String).void }
      def raise_bad_runtime_version(message)
        match = message.match(RUNTIME_VERSION_REQUIREMENT)
        return unless match

        Dependabot.logger.warn(message)
        raise ToolVersionNotSupported.new(RUNTIME_TOOL_NAME, T.must(match[:required]), T.must(match[:current]))
      end

      sig { params(message: String).returns(T.noreturn) }
      def raise_invalid_workspace_configuration(message)
        reason = message.match(WORKSPACE_CONFIGURATION_REASON)&.[](:reason)&.strip

        Dependabot.logger.warn(message)
        raise DependencyFileNotResolvable,
              "#{path_of(PNPM_WORKSPACE_FILE_NAME)} is not a valid pnpm workspace definition" \
              "#{": #{reason}" unless reason.to_s.empty?}"
      end

      # The file closest to the repository root, since pnpm ran from there
      sig { params(file_name: String).returns(String) }
      def path_of(file_name)
        file = dependency_files
               .select { |f| File.basename(f.name) == file_name }
               .min_by { |f| f.name.length }

        file ? file.path : file_name
      end
    end
  end
end
