# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/dependency_change_builder"
require "dependabot/updater/dependency_group_change_batch"
require "dependabot/updater/semver_grouping_rules"
require "dependabot/workspace"
require "dependabot/updater/security_update_helpers"
require "dependabot/service"
require "dependabot/notices"
require "dependabot/update_checkers/base"
require "dependabot/update_checkers/cooldown_calculation"

# This module contains the methods required to build a DependencyChange for
# a single DependencyGroup.
#
# When included in an Operation it expects the following to be available:
# - job: the current Dependabot::Job object
# - dependency_snapshot: the Dependabot::DependencySnapshot of the current state
# - error_handler: a Dependabot::UpdaterErrorHandler to report any problems to
#
module Dependabot
  class Updater
    extend T::Sig

    # rubocop:disable-next Metrics/ModuleLength
    module GroupUpdateCreation
      extend T::Sig
      extend T::Helpers
      include PullRequestHelpers
      include SecurityUpdateHelpers

      abstract!

      sig do
        params(
          dependency_snapshot: Dependabot::DependencySnapshot,
          error_handler: Dependabot::Updater::ErrorHandler,
          job: Dependabot::Job,
          group: Dependabot::DependencyGroup
        ).void
      end
      def initialize(dependency_snapshot, error_handler, job, group)
        @dependency_snapshot = dependency_snapshot
        @error_handler = error_handler
        @job = job
        @group = group
      end

      sig { returns(Dependabot::DependencySnapshot) }
      attr_reader :dependency_snapshot

      sig { returns(Dependabot::Updater::ErrorHandler) }
      attr_reader :error_handler

      sig { returns(Dependabot::Job) }
      attr_reader :job

      sig { returns(Dependabot::DependencyGroup) }
      attr_reader :group

      sig { returns(T::Hash[String, Dependabot::Service::ErrorRecord]) }
      def security_update_failures
        @security_update_failures ||= T.let({}, T.nilable(T::Hash[String, Dependabot::Service::ErrorRecord]))
      end

      # Names of dependencies the group's update-types rules rejected. Outside group-by-name
      # groups they are left for individual updates, so the group must not report them as failed.
      sig { returns(T::Set[String]) }
      def semver_rejected_dependency_names
        @semver_rejected_dependency_names ||= T.let(Set.new, T.nilable(T::Set[String]))
      end

      # Names of dependencies that vanished from the files because an earlier update in the
      # group removed them, which resolves any advisory against them.
      sig { returns(T::Set[String]) }
      def removed_dependency_names
        @removed_dependency_names ||= T.let(Set.new, T.nilable(T::Set[String]))
      end

      # Names of dependencies that have advisories in the job, none of which cover the installed version, so a
      # security update was not needed for them. Only names that end up neither updated, diagnosed nor handled are
      # reported, which in practice means those from the all-versions-ignored and update-types branches of
      # #compile_updates_for: the other branches mark the dependency handled first.
      sig { returns(T::Set[String]) }
      def not_vulnerable_dependency_names
        @not_vulnerable_dependency_names ||= T.let(Set.new, T.nilable(T::Set[String]))
      end

      # Why each group dependency was skipped without being marked handled, per directory and keyed by
      # lower-cased name. Reported with a security update that failed without a diagnosis.
      sig { returns(T::Hash[String, T::Array[String]]) }
      def skipped_dependency_reasons
        @skipped_dependency_reasons ||= T.let({}, T.nilable(T::Hash[String, T::Array[String]]))
      end

      # The update checker's lowest security fix version for each dependency it checked, keyed by lower-cased name.
      sig { returns(T::Hash[String, T.nilable(String)]) }
      def lowest_security_fix_versions
        @lowest_security_fix_versions ||= T.let({}, T.nilable(T::Hash[String, T.nilable(String)]))
      end

      sig { params(dependency_name: String, reason: String).void }
      def record_skipped_dependency(dependency_name, reason)
        entry = @compiling_directory ? "#{@compiling_directory}: #{reason}" : reason
        reasons = skipped_dependency_reasons[dependency_name.downcase] ||= []
        reasons << entry unless reasons.include?(entry)
      end

      # Returns a Dependabot::DependencyChange object that encapsulates the
      # outcome of attempting to update every dependency iteratively which
      # can be used for PR creation.
      # rubocop:disable Metrics/AbcSize
      # rubocop:disable Metrics/MethodLength
      # rubocop:disable Metrics/PerceivedComplexity
      # rubocop:disable Metrics/CyclomaticComplexity
      sig do
        params(
          group: Dependabot::DependencyGroup,
          dependency_files: T::Array[Dependabot::DependencyFile],
          workspace_files: T.nilable(T::Array[Dependabot::DependencyFile])
        ).returns(T.nilable(Dependabot::DependencyChange))
      end
      def compile_all_dependency_changes_for(
        group,
        dependency_files: dependency_snapshot.dependency_files,
        workspace_files: nil
      )
        prepare_workspace
        materialize_workspace_files(workspace_files) if workspace_files

        group_changes = Dependabot::Updater::DependencyGroupChangeBatch.new(
          initial_dependency_files: dependency_files
        )

        # deduplicate the dependencies.
        original_dependencies = dependency_snapshot.dependencies

        # log the original dependencies and job specified dependencies.
        Dependabot.logger.info("Dependency Snapshot: #{original_dependencies.map(&:name).join(', ')}")
        Dependabot.logger.info("Job specified dependencies: #{Set.new(job.dependencies || []).to_a.join(', ')}")

        # A list of notices that will be used in PR messages and/or sent to the dependabot github alerts.
        notices = dependency_snapshot.notices

        Dependabot.logger.info("Updating the #{job.source.directory} directory.")
        @compiling_directory = T.let(job.source.directory || "/", T.nilable(String))
        # Kept local until the aggregate change passes validation, since a rejected change is never submitted.
        removed_names = T.let(Set.new, T::Set[String])
        handled_before_group = dependency_snapshot.handled_dependencies.to_a
        group.dependencies.each do |dependency|
          # We still want to update a dependency if it's been updated in another manifest files,
          # but we should skip it if it's been updated in _the same_ manifest file
          next if skip_dependency?(dependency, group)

          # Get the current state of the dependency files for use in this iteration, filter by directory
          dependency_files = group_changes.current_dependency_files(job)

          # Reparse the current files
          reparsed_dependencies = dependency_file_parser(dependency_files).parse
          group_dependency_name = dependency.name
          dependency = reparsed_dependencies.find { |d| d.name == group_dependency_name }

          # If the dependency can not be found in the reparsed files then it was likely removed by a previous
          # dependency update
          removed_names << group_dependency_name.downcase if dependency.nil?
          next if dependency.nil?

          # If the dependency version changed, then we can deduce that the dependency was updated already.
          original_dependency = original_dependencies.find { |d| d.name == dependency.name }
          updated_dependency = deduce_updated_dependency(dependency, original_dependency)
          unless updated_dependency.nil?
            record_incidental_update(dependency, updated_dependency, dependency_files, group, group_changes)
            next
          end

          updated_dependencies = compile_updates_for(dependency, dependency_files, group)
          if original_dependency &&
             Dependabot::UpdateCheckers::CooldownCalculation.cooldown_date_unavailable?(dependency)
            original_dependency.metadata[
              Dependabot::UpdateCheckers::CooldownCalculation::DATE_UNAVAILABLE_METADATA_KEY
            ] = true
          end
          next unless updated_dependencies.any?

          lead_dependency = updated_dependencies.find do |dep|
            dep.name.casecmp(dependency.name)&.zero?
          end

          next unless lead_dependency

          dependency_change = create_change_for(lead_dependency, updated_dependencies, dependency_files, group)

          # Move on to the next dependency using the existing files if we
          # could not create a change for any reason
          unless dependency_change
            Dependabot.logger.info(
              "Skipping #{lead_dependency.name} in group #{group.name}: " \
              "No dependency change was created"
            )
            next
          end

          # Store the updated files for the next loop
          group_changes.merge(dependency_change)
          store_changes(dependency)
        end

        record_late_incidental_updates(group, original_dependencies, group_changes, handled_before_group)

        removed_names.each { |name| record_skipped_dependency(name, "not-in-dependency-files") }
        confirm_removals_in_final_files(group_changes.current_dependency_files(job), removed_names)

        group_notices = notices + group_changes.notices
        add_cooldown_date_unavailable_notice(group_notices, original_dependencies)

        # Create a single Dependabot::DependencyChange that aggregates everything we've updated
        # into a single object we can pass to PR creation.
        dependency_change = Dependabot::DependencyChange.new(
          job: job,
          updated_dependencies: group_changes.updated_dependencies,
          updated_dependency_files: group_changes.updated_dependency_files,
          dependency_group: group,
          notices: group_notices
        )

        unless dependency_change.all_have_previous_version?
          log_missing_previous_version(dependency_change)
          return nil
        end

        log_resolved_by_removal(removed_names, original_dependencies)
        removed_dependency_names.merge(removed_names)

        # Send warning alerts to the API if any warning notices are present.
        # Note that only notices with notice.show_alert set to true will be sent.
        record_warning_notices(notices) if notices.any?

        dependency_change
      ensure
        @compiling_directory = nil
        cleanup_created_workspace_files(workspace_files) if workspace_files
        cleanup_workspace
      end

      sig { params(group: Dependabot::DependencyGroup).returns(T.nilable(Dependabot::DependencyChange)) }
      def compile_all_dependency_changes_for_directories(group)
        working_files_by_path = T.let(
          dependency_snapshot.all_dependency_files.to_h { |file| [file.path, file] },
          T::Hash[String, Dependabot::DependencyFile]
        )
        changed_files_by_path = T.let({}, T::Hash[String, Dependabot::DependencyFile])
        initial_paths = T.let(working_files_by_path.keys.to_set, T::Set[String])
        created_paths = T.let(Set.new, T::Set[String])
        dependency_changes = T.must(job.source.directories).filter_map do |directory|
          job.source.directory = directory
          dependency_snapshot.current_directory = directory

          dependency_files = working_dependency_files_for(directory, working_files_by_path, created_paths)
          change = compile_all_dependency_changes_for(
            group,
            dependency_files: dependency_files,
            workspace_files: changed_files_by_path.values
          )
          change&.updated_dependencies&.each do |dependency|
            dependency.directory = directory
            dependency.metadata[:directory] = directory
          end
          change&.updated_dependency_files&.each do |file|
            apply_file_change(file, working_files_by_path, changed_files_by_path, initial_paths, created_paths)
          end
          change
        end

        first_change = dependency_changes.first
        if first_change
          first_change.merge_changes!(T.must(dependency_changes[1..-1])) if dependency_changes.count > 1
          first_change.updated_dependency_files.replace(changed_files_by_path.values)
        end
        first_change
      end

      sig do
        params(
          file: Dependabot::DependencyFile,
          working_files_by_path: T::Hash[String, Dependabot::DependencyFile],
          changed_files_by_path: T::Hash[String, Dependabot::DependencyFile],
          initial_paths: T::Set[String],
          created_paths: T::Set[String]
        ).void
      end
      def apply_file_change(file, working_files_by_path, changed_files_by_path, initial_paths, created_paths)
        # Fetched manifests omit tracked artifacts such as vendored files.
        unless file.operation == Dependabot::DependencyFile::Operation::CREATE || created_paths.include?(file.path)
          initial_paths.add(file.path)
        end

        if file.deleted?
          working_files_by_path.delete(file.path)
          if initial_paths.include?(file.path)
            changed_files_by_path[file.path] =
              file
          else
            changed_files_by_path.delete(file.path)
          end
          return
        end

        working_file = file.dup
        if initial_paths.include?(file.path)
          working_file.operation = Dependabot::DependencyFile::Operation::UPDATE
        else
          working_file.operation = Dependabot::DependencyFile::Operation::CREATE
          created_paths.add(file.path)
        end
        working_files_by_path[file.path] = working_file
        changed_files_by_path[file.path] = working_file
      end

      sig do
        params(
          directory: String,
          working_files_by_path: T::Hash[String, Dependabot::DependencyFile],
          created_paths: T::Set[String]
        ).returns(T::Array[Dependabot::DependencyFile])
      end
      def working_dependency_files_for(directory, working_files_by_path, created_paths)
        original_aliases = dependency_snapshot.dependency_files
        original_paths = original_aliases.to_h { |file| [file.path, true] }
        files = original_aliases.filter_map do |file_alias|
          working_file = working_files_by_path[file_alias.path]
          if working_file
            rebase_dependency_file(
              working_file,
              file_alias.name,
              directory,
              support_file: file_alias.support_file?
            )
          end
        end

        created_paths.each do |path|
          next if original_paths.key?(path)

          working_file = working_files_by_path[path]
          next unless working_file
          next if working_file.vendored_file?

          relative_name = Pathname.new(path).relative_path_from(Pathname.new(directory)).to_s
          files << rebase_dependency_file(working_file, relative_name, directory)
        end
        files
      end

      sig do
        params(
          file: Dependabot::DependencyFile,
          name: String,
          directory: String,
          support_file: T::Boolean
        ).returns(Dependabot::DependencyFile)
      end
      def rebase_dependency_file(file, name, directory, support_file: file.support_file?)
        rebased_file = file.dup
        rebased_file.name = name
        rebased_file.directory = directory
        rebased_file.support_file = support_file
        rebased_file
      end

      sig do
        params(
          notices: T::Array[Dependabot::Notice],
          dependencies: T::Array[Dependabot::Dependency]
        ).void
      end
      def add_cooldown_date_unavailable_notice(notices, dependencies)
        return unless dependencies.any? do |dependency|
          Dependabot::UpdateCheckers::CooldownCalculation.cooldown_date_unavailable?(dependency)
        end

        notice = Dependabot::DependencyChangeBuilder.cooldown_date_unavailable_notice(
          package_manager_name: job.package_manager
        )
        notices << notice unless notices.any? { |existing_notice| existing_notice.to_h == notice.to_h }
      end

      sig { params(dependency: Dependabot::Dependency, group: Dependabot::DependencyGroup).returns(T::Boolean) }
      def skip_dependency?(dependency, group)
        # Skip dependencies that belong to a different directory than the one currently being processed
        if other_directory_dependency?(dependency)
          record_skipped_dependency(dependency.name, "belongs-to-another-directory")
          return true
        end

        # Check if dependency has already been handled
        handled_dependency = dependency_snapshot.handled_dependencies.include?(dependency.name)

        # Check if the job is refreshing this specific group
        refreshing_this_group = job.dependency_group_to_refresh == group.name

        # Include all dependencies when refreshing the group.
        if handled_dependency && !refreshing_this_group
          Dependabot.logger.info(
            "Skipping #{dependency.name} in group #{group.name} as it has already been handled by a previous group"
          )
          return true
        end

        false
      end

      # rubocop:enable Metrics/CyclomaticComplexity
      # rubocop:enable Metrics/PerceivedComplexity
      # rubocop:enable Metrics/AbcSize
      # rubocop:enable Metrics/MethodLength

      sig { params(dependency: Dependabot::Dependency).returns(T::Boolean) }
      def other_directory_dependency?(dependency)
        return false unless dependency.directory

        Pathname.new(dependency.directory).cleanpath.to_s != Pathname.new(job.source.directory || "/").cleanpath.to_s
      end

      sig { params(dependency_change: Dependabot::DependencyChange).void }
      def log_missing_previous_version(dependency_change)
        deps_no_previous_version = dependency_change.updated_dependencies.reject(&:previous_version).map(&:name)
        deps_no_change = dependency_change.updated_dependencies.reject(&:requirements_changed?).map(&:name)
        msg = "Skipping change to group #{group.name} in directory #{job.source.directory}: "
        if deps_no_previous_version.any?
          msg += "Previous version was not provided for: '#{deps_no_previous_version.join(', ')}' "
        end
        msg += "No requirements change for: '#{deps_no_change.join(', ')}'" if deps_no_change.any?
        Dependabot.logger.info(msg)
      end

      sig { params(dependency_files: T::Array[Dependabot::DependencyFile]).returns(Dependabot::FileParsers::Base) }
      def dependency_file_parser(dependency_files)
        Dependabot::FileParsers.for_package_manager(job.package_manager).new(
          dependency_files: dependency_files,
          repo_contents_path: job.repo_contents_path,
          source: job.source,
          credentials: job.credentials,
          reject_external_code: job.reject_external_code?,
          options: job.experiments
        )
      end

      # This method generates a DependencyChange from the current files and
      # list of dependencies to be updated
      #
      # This method **must** return false in the event of an error
      sig do
        params(
          lead_dependency: Dependabot::Dependency,
          updated_dependencies: T::Array[Dependabot::Dependency],
          dependency_files: T::Array[Dependabot::DependencyFile],
          dependency_group: Dependabot::DependencyGroup
        )
          .returns(T.any(Dependabot::DependencyChange, FalseClass))
      end
      def create_change_for(lead_dependency, updated_dependencies, dependency_files, dependency_group)
        Dependabot.logger.info(
          "Creating dependency change for #{lead_dependency.name} (#{lead_dependency.version}) " \
          "in group #{dependency_group.name}"
        )

        Dependabot::DependencyChangeBuilder.create_from(
          job: job,
          dependency_files: dependency_files,
          updated_dependencies: updated_dependencies,
          change_source: dependency_group
        )
      rescue Dependabot::InconsistentRegistryResponse => e
        error_handler.log_dependency_error(
          dependency: lead_dependency,
          error: e,
          error_type: "inconsistent_registry_response",
          error_detail: e.message
        )

        false
      rescue StandardError => e
        error_handler.handle_dependency_error(error: e, dependency: lead_dependency, dependency_group: dependency_group)

        false
      end

      # This method determines which dependencies must change given a target
      # 'lead' dependency we want to update.
      #
      # This may return more than 1 dependency since the ecosystem-specific
      # tooling may find collaborators which need to be updated in lock-step.
      #
      # This method **must** must return an Array when it errors
      #
      sig do
        params(
          dependency: Dependabot::Dependency,
          dependency_files: T::Array[Dependabot::DependencyFile],
          group: Dependabot::DependencyGroup
        )
          .returns(T::Array[Dependabot::Dependency])
      end
      def compile_updates_for(dependency, dependency_files, group) # rubocop:disable Metrics/MethodLength, Metrics/AbcSize
        checker = update_checker_for(
          dependency,
          dependency_files,
          group,
          raise_on_ignored: raise_on_ignored?(dependency)
        )

        log_checking_for_update(dependency)
        record_blocked_version_ignored(
          job: job, dependency: dependency, operation: BlockedVersionsOperation::GROUP_UPDATE
        )

        if all_versions_ignored?(dependency, checker)
          record_skipped_dependency(dependency.name, "all-versions-ignored")
          note_security_update_ignored(dependency, checker, group)
          mark_handled_for_group_by_name(dependency, group, "all versions ignored")
          return []
        end
        unless semver_rules_allow_grouping?(group, dependency, checker)
          record_skipped_dependency(dependency.name, "update-types-rejected")
          note_semver_rejected(dependency, checker, group)
          mark_handled_for_group_by_name(dependency, group, "semver rules reject grouping")
          return []
        end

        # Consider the dependency handled so no individual PR is raised since it is in this group.
        # Even if update is not possible, etc.
        dependency_snapshot.add_handled_dependencies(dependency.name)

        if checker.up_to_date?
          log_up_to_date(dependency)

          # Check if this up-to-date dependency has security advisories but no fix
          note_security_update_not_found(dependency, checker, group)
          return []
        end

        requirements_to_unlock = requirements_to_unlock(checker)
        log_requirements_for_update(requirements_to_unlock, checker)

        if requirements_to_unlock == :update_not_possible
          Dependabot.logger.info(
            "No update possible for #{dependency.name} #{dependency.version}"
          )

          # Check if this is a security update with vulnerability audit explanation
          note_security_update_not_possible(dependency, checker, group)
          return []
        end

        checker.updated_dependencies(
          requirements_to_unlock: requirements_to_unlock
        )
      rescue Dependabot::InconsistentRegistryResponse => e
        dependency_snapshot.add_handled_dependencies(dependency.name)
        error_handler.log_dependency_error(
          dependency: dependency,
          error: e,
          error_type: "inconsistent_registry_response",
          error_detail: e.message
        )
        [] # return an empty set
      rescue StandardError => e
        # If there was an error we might not be able to determine if the dependency is in this
        # group due to semver grouping, so we consider it handled to avoid raising an individual PR.
        dependency_snapshot.add_handled_dependencies(dependency.name)

        # updated_dependencies can raise AllVersionsIgnored after requirements_to_unlock
        # succeeds; for a non-security job that means "no update possible", so skip it.
        if e.is_a?(Dependabot::AllVersionsIgnored) && !job.security_updates_only?
          Dependabot.logger.info("All updates for #{dependency.name} were ignored")
          return []
        end

        error_handler.handle_dependency_error(error: e, dependency: dependency, dependency_group: group)
        [] # return an empty set
      end

      sig { params(dependency: Dependabot::Dependency, group: Dependabot::DependencyGroup, reason: String).void }
      def mark_handled_for_group_by_name(dependency, group, reason)
        return unless group.group_by_dependency_name?

        Dependabot.logger.info(
          "Marking #{dependency.name} as handled (#{reason}) " \
          "within group-by-name group '#{group.name}'"
        )
        dependency_snapshot.add_handled_dependencies(dependency.name)
      end

      sig { params(dependency: Dependabot::Dependency).void }
      def log_up_to_date(dependency)
        Dependabot.logger.info(
          "No update needed for #{dependency.name} #{dependency.version}"
        )
      end

      sig { params(dependency: Dependabot::Dependency).returns(T::Boolean) }
      def raise_on_ignored?(dependency)
        job.ignore_conditions_for(dependency).any?
      end

      sig do
        params(
          dependency: Dependabot::Dependency,
          dependency_files: T::Array[Dependabot::DependencyFile],
          dependency_group: Dependabot::DependencyGroup,
          raise_on_ignored: T::Boolean
        )
          .returns(Dependabot::UpdateCheckers::Base)
      end
      def update_checker_for(dependency, dependency_files, dependency_group, raise_on_ignored:)
        Dependabot::UpdateCheckers.for_package_manager(job.package_manager).new(
          dependency: dependency,
          dependency_files: dependency_files,
          repo_contents_path: job.repo_contents_path,
          credentials: job.credentials,
          ignored_versions: job.ignore_conditions_for(dependency),
          security_advisories: job.security_advisories_for(dependency),
          raise_on_ignored: raise_on_ignored,
          requirements_update_strategy: job.requirements_update_strategy,
          dependency_group: dependency_group,
          update_cooldown: job.security_updates_only? ? nil : job.cooldown,
          options: job.experiments
        )
      end

      sig { params(dependency: Dependabot::Dependency).void }
      def log_checking_for_update(dependency)
        Dependabot.logger.info(
          "Checking if #{dependency.name} #{dependency.version} needs updating"
        )
        job.log_ignore_conditions_for(dependency)
      end

      sig { params(dependency: Dependabot::Dependency, checker: Dependabot::UpdateCheckers::Base).returns(T::Boolean) }
      def all_versions_ignored?(dependency, checker)
        if job.security_updates_only?
          lowest_security_fix_version = checker.lowest_security_fix_version
          lowest_security_fix_versions[dependency.name.downcase] ||= lowest_security_fix_version&.to_s
          Dependabot.logger.info("Lowest security fix version is #{lowest_security_fix_version}")
        else
          Dependabot.logger.info("Latest version is #{checker.latest_version}")
        end
        false
      rescue Dependabot::AllVersionsIgnored
        Dependabot.logger.info("All updates for #{dependency.name} were ignored")
        true
      end

      # This method applies "SemVer Grouping" rules: if the latest update is greater than the update-types,
      # then it should not be in the group, but be an individual PR, or in another group that fits it.
      # SemVer Grouping rules have to be applied after we have a checker, because we need to know the latest version.
      # Other rules are applied earlier in the process.
      sig do
        params(
          group: Dependabot::DependencyGroup,
          dependency: Dependabot::Dependency,
          checker: Dependabot::UpdateCheckers::Base
        )
          .returns(T::Boolean)
      end
      def semver_rules_allow_grouping?(group, dependency, checker)
        SemverGroupingRules.new(job: job).allow_grouping?(group, dependency, checker) do
          requirements_to_unlock(checker)
        end
      end

      sig { params(checker: Dependabot::UpdateCheckers::Base).returns(Symbol) }
      def requirements_to_unlock(checker)
        if !checker.requirements_unlocked_or_can_be?
          if checker.can_update?(requirements_to_unlock: :none) then :none
          else
            :update_not_possible
          end
        elsif checker.can_update?(requirements_to_unlock: :own) then :own
        elsif checker.can_update?(requirements_to_unlock: :all) then :all
        else
          :update_not_possible
        end
      rescue Dependabot::AllVersionsIgnored
        # Security updates rely on this being surfaced to halt the run, so only
        # non-security jobs treat every ignored version as "no update possible".
        Kernel.raise if job.security_updates_only?

        Dependabot.logger.info("All updates for #{checker.dependency.name} were ignored")
        :update_not_possible
      end

      sig { params(requirements_to_unlock: Symbol, checker: Dependabot::UpdateCheckers::Base).void }
      def log_requirements_for_update(requirements_to_unlock, checker)
        Dependabot.logger.info("Requirements to unlock #{requirements_to_unlock}")

        return unless checker.respond_to?(:requirements_update_strategy)

        Dependabot.logger.info(
          "Requirements update strategy #{checker.requirements_update_strategy&.serialize}"
        )
      end

      sig { params(group: Dependabot::DependencyGroup).void }
      def warn_group_is_empty(group)
        Dependabot.logger.warn(
          "Skipping update group for '#{group.name}' as it does not match any allowed dependencies."
        )

        return unless Dependabot.logger.debug?

        Dependabot.logger.debug(<<~DEBUG.chomp)
          The configuration for this group is:

          #{group.to_config_yaml}
        DEBUG
      end

      sig { void }
      def prepare_workspace
        return unless job.clone? && job.repo_contents_path

        Dependabot::Workspace.setup(
          repo_contents_path: T.must(job.repo_contents_path),
          directory: Pathname.new(job.source.directory || "/").cleanpath
        )
      end

      sig { params(files: T::Array[Dependabot::DependencyFile]).void }
      def materialize_workspace_files(files)
        return unless job.clone? && job.repo_contents_path

        files.each do |file|
          path = File.join(T.must(job.repo_contents_path), file.path.delete_prefix("/"))
          if file.deleted?
            FileUtils.rm_f(path)
            next
          end

          FileUtils.mkdir_p(File.dirname(path))
          if file.type == "submodule"
            materialize_workspace_submodule(file)
          elsif file.type == "symlink"
            FileUtils.rm_f(path)
            FileUtils.ln_s(T.must(file.symlink_target), path)
          else
            FileUtils.rm_f(path)
            File.binwrite(path, file.decoded_content)
            FileUtils.chmod(file.mode == Dependabot::DependencyFile::Mode::EXECUTABLE ? 0o755 : 0o644, path)
          end
        end
      end

      sig { params(file: Dependabot::DependencyFile).void }
      def materialize_workspace_submodule(file)
        repo_contents_path = T.must(job.repo_contents_path)
        SharedHelpers.run_shell_command(
          [
            "git", "update-index", "--add", "--cacheinfo",
            [
              Dependabot::DependencyFile::Mode::SUBMODULE,
              file.decoded_content,
              file.path.delete_prefix("/")
            ].join(",")
          ],
          cwd: repo_contents_path
        )
      end

      sig { params(files: T::Array[Dependabot::DependencyFile]).void }
      def cleanup_created_workspace_files(files)
        return unless job.clone? && job.repo_contents_path

        files.select { |file| file.operation == Dependabot::DependencyFile::Operation::CREATE }.each do |file|
          path = File.join(T.must(job.repo_contents_path), file.path.delete_prefix("/"))
          FileUtils.rm_rf(path)
        end
      end

      sig do
        params(dependency: Dependabot::Dependency)
          .returns(T.nilable(T::Array[Dependabot::Workspace::ChangeAttempt]))
      end
      def store_changes(dependency)
        return unless job.clone? && job.repo_contents_path

        Dependabot::Workspace.store_change(memo: "Updating #{dependency.name}")
      end

      sig { void }
      def cleanup_workspace
        return unless job.clone? && job.repo_contents_path

        Dependabot::Workspace.cleanup!
      end

      sig { params(group: Dependabot::DependencyGroup).returns(T::Boolean) }
      def pr_exists_for_dependency_group?(group)
        !find_existing_group_pr(group).nil?
      end

      sig { params(group: Dependabot::DependencyGroup).returns(T.nilable(Dependabot::Job::ExistingGroupPullRequest)) }
      def find_existing_group_pr(group)
        job.existing_group_pull_requests.find do |pr|
          next false unless pr.dependency_group_name == group.name

          existing_pr_covers_job_directories?(pr)
        end
      end

      sig { params(pull_request: Dependabot::Job::ExistingGroupPullRequest).returns(T::Boolean) }
      def existing_pr_covers_job_directories?(pull_request)
        dependencies = pull_request.dependencies

        # Old PRs without directory info — treat as match (backward compat).
        # Only enforce directory matching when ALL dependencies include a directory,
        # consistent with DependencyChange#matches_existing_pr? and PullRequest#using_directory?.
        return true if dependencies.nil? || !dependencies.all?(&:directory)

        pr_directories = dependencies.filter_map(&:directory)
        job_directories = job.source.directories || [job.source.directory || "/"]
        normalized_job_dirs = job_directories.map { |d| Pathname.new(d).cleanpath.to_s }.uniq
        normalized_pr_dirs = pr_directories.map { |d| Pathname.new(d).cleanpath.to_s }.uniq

        # Match when the PR's directories are a subset of the job's directories.
        # A PR only records the directories that actually had updates, so it can
        # legitimately cover fewer directories than the job is configured with.
        # A PR covering directories outside the job's scope is stale or belongs
        # to a different configuration, so it is not a match.
        (normalized_pr_dirs - normalized_job_dirs).empty?
      end

      sig do
        params(
          dependency: T.nilable(Dependabot::Dependency),
          original_dependency: T.nilable(Dependabot::Dependency)
        )
          .returns(T.nilable(Dependabot::Dependency))
      end
      def deduce_updated_dependency(dependency, original_dependency)
        return nil if dependency.nil? || original_dependency.nil?
        return nil if original_dependency.version == dependency.version

        Dependabot.logger.info(
          "Skipping #{dependency.name} as it has already been updated to #{dependency.version}"
        )
        dependency_snapshot.handled_dependencies << dependency.name

        dependency_params = {
          name: dependency.name,
          version: dependency.version,
          previous_version: original_dependency.version,
          requirements: dependency.requirements,
          previous_requirements: original_dependency.requirements,
          package_manager: dependency.package_manager
        }

        Dependabot::Dependency.new(**dependency_params)
      end

      # When an earlier update in the group already moved this dependency in the lockfile, bump its
      # package.json ranges to match, as they would have been had it been updated first.
      sig do
        params(
          dependency: Dependabot::Dependency,
          updated_dependency: Dependabot::Dependency,
          dependency_files: T::Array[Dependabot::DependencyFile],
          group: Dependabot::DependencyGroup,
          group_changes: Dependabot::Updater::DependencyGroupChangeBatch
        ).void
      end
      def record_incidental_update(dependency, updated_dependency, dependency_files, group, group_changes)
        change = incidental_npm_requirements_change(dependency, dependency_files, group)
        if change
          group_changes.merge(change)
          store_changes(dependency)
        else
          group_changes.add_updated_dependency(updated_dependency)
        end
      end

      sig do
        params(
          dependency: Dependabot::Dependency,
          dependency_files: T::Array[Dependabot::DependencyFile],
          group: Dependabot::DependencyGroup
        ).returns(T.nilable(Dependabot::DependencyChange))
      end
      def incidental_npm_requirements_change(dependency, dependency_files, group)
        return unless incidental_npm_requirements_bump?(dependency)

        version = T.must(dependency.numeric_version)
        # Update-type ignore ranges are relative to the version before the group's updates
        original_dependency = T.must(dependency_snapshot.dependencies.find { |dep| dep.name == dependency.name })
        checker = update_checker_for(original_dependency, dependency_files, group, raise_on_ignored: false)
        return unless checker.requirements_update_strategy == RequirementsUpdateStrategy::BumpVersions
        return if checker.ignore_requirements.any? { |requirement| requirement.satisfied_by?(version) }

        requirements = bumped_requirements(dependency, version)
        return if requirements == dependency.requirements

        bumped_dependency = Dependabot::Dependency.new(
          name: dependency.name,
          version: dependency.version,
          previous_version: original_dependency.version,
          requirements: requirements,
          previous_requirements: dependency.requirements,
          package_manager: dependency.package_manager
        )
        create_change_for(bumped_dependency, [bumped_dependency], dependency_files, group) || nil
      rescue StandardError => e
        Dependabot.logger.info("Could not bump requirements for incidental update to #{dependency.name}: #{e.message}")
        nil
      end

      # A group member checked before a later update in the group moved it in the lockfile is not revisited by
      # the main loop, so record it (bumping its ranges where allowed) once all the group's updates have been made.
      sig do
        params(
          group: Dependabot::DependencyGroup,
          original_dependencies: T::Array[Dependabot::Dependency],
          group_changes: Dependabot::Updater::DependencyGroupChangeBatch,
          handled_before_group: T::Array[String]
        ).void
      end
      def record_late_incidental_updates(group, original_dependencies, group_changes, handled_before_group)
        return unless job.package_manager == "npm_and_yarn"

        members = group.dependencies.reject { |dep| other_directory_dependency?(dep) }
        names = members.map(&:name) - group_changes.updated_dependencies.map(&:name) - handled_before_group
        dependency_file_parser(group_changes.current_dependency_files(job)).parse.each do |dependency|
          next unless names.include?(dependency.name)

          original_dependency = original_dependencies.find { |dep| dep.name == dependency.name }
          updated_dependency = deduce_updated_dependency(dependency, original_dependency)
          next unless updated_dependency

          files = group_changes.current_dependency_files(job)
          record_incidental_update(dependency, updated_dependency, files, group, group_changes)
        end
      end

      sig do
        params(dependency: Dependabot::Dependency, version: Dependabot::Version)
          .returns(T::Array[Dependabot::DependencyRequirement])
      end
      def bumped_requirements(dependency, version)
        dependency.requirements.map do |requirement|
          T.must(
            NpmAndYarn::UpdateChecker::RequirementsUpdater.new(
              requirements: [requirement],
              updated_source: requirement.source_hash,
              latest_resolvable_version: version,
              update_strategy: RequirementsUpdateStrategy::BumpVersions
            ).updated_requirements.first
          )
        end
      end

      sig { params(dependency: Dependabot::Dependency).returns(T::Boolean) }
      def incidental_npm_requirements_bump?(dependency)
        return false unless dependency.package_manager == "npm_and_yarn" && dependency.top_level?
        return false if job.security_updates_only? || dependency.numeric_version.nil?

        # Workspaces resolving different versions can't all be bumped to a single version
        all_versions = dependency.metadata_dependencies(:all_versions) || []
        declared_versions = all_versions.select { |dep| dep.requirements.any? }
        declared_versions.map(&:version).uniq.size <= 1
      end

      # Diagnoses why a dependency with a security advisory could not be updated in the
      # directory currently being compiled. Nothing is reported here: see
      # #report_security_update_failures.
      sig do
        params(
          dependency: Dependabot::Dependency,
          checker: Dependabot::UpdateCheckers::Base,
          group: Dependabot::DependencyGroup
        ).void
      end
      def note_security_update_not_possible(dependency, checker, group)
        return note_security_update_not_needed(dependency) unless security_update_required?(dependency, checker)

        log_security_dependency_details(dependency)
        conflicting_dependencies = checker.conflicting_dependencies
        explanation = vulnerability_conflict_explanation(conflicting_dependencies)
        if explanation
          Dependabot.logger.info(
            "Security update not possible for #{dependency.name} in group #{group.name}: #{explanation}"
          )
        else
          Dependabot.logger.info(
            "Security update not possible for #{dependency.name} in group #{group.name}"
          )
        end

        note_security_update_failure(
          dependency,
          Dependabot::Service::ErrorRecord.new(
            error_type: "security_update_not_possible",
            error_details: security_update_not_possible_error_details(checker, conflicting_dependencies:),
            dependency: nil
          )
        )
      end

      # Reported once per job, with the other security update failures noted here.
      sig { params(dependency: Dependabot::Dependency).void }
      def note_security_update_not_needed(dependency)
        # With no advisory at all the job cannot tell whether the version is affected.
        return if job.security_advisories_for(dependency).none?

        not_vulnerable_dependency_names << dependency.name.downcase
      end

      sig do
        params(
          dependency: Dependabot::Dependency,
          checker: Dependabot::UpdateCheckers::Base
        ).returns(T::Boolean)
      end
      def security_update_required?(dependency, checker)
        security_advisories = job.security_advisories_for(dependency)
        return false if security_advisories.none?

        checker.vulnerable?
      end

      sig { params(dependency: Dependabot::Dependency).void }
      def log_security_dependency_details(dependency)
        versions = dependency.all_versions.compact.uniq
        requirements = dependency.requirements.map do |requirement|
          "#{requirement.file || 'unknown file'}: #{requirement.requirement || 'none'}"
        end.uniq

        Dependabot.logger.info(
          "Security advisory check for #{dependency.name}: versions=#{versions.inspect}, " \
          "requirements=#{requirements.inspect}"
        )
      end

      # Returns the vulnerability auditor's explanation for why no fix is available, if it ran.
      sig do
        params(conflicting_dependencies: T::Array[Dependabot::UpdateCheckers::Conflict]).returns(T.nilable(String))
      end
      def vulnerability_conflict_explanation(conflicting_dependencies)
        conflict = conflicting_dependencies.find do |candidate|
          candidate.key?("explanation") && !candidate.key?("dependency_name")
        end
        return nil unless conflict

        explanation = conflict["explanation"]
        explanation.is_a?(String) ? explanation : nil
      end

      sig do
        params(
          dependency: Dependabot::Dependency,
          checker: Dependabot::UpdateCheckers::Base,
          group: Dependabot::DependencyGroup
        ).void
      end
      def note_security_update_not_found(dependency, checker, group)
        return note_security_update_not_needed(dependency) unless security_update_required?(dependency, checker)

        Dependabot.logger.info(
          "Security update not found for #{dependency.name} in group #{group.name} - " \
          "dependency is up to date but still vulnerable"
        )
        note_security_update_failure(
          dependency,
          Dependabot::Service::ErrorRecord.new(
            error_type: "security_update_not_found",
            error_details: {
              "dependency-name": checker.dependency.name,
              "dependency-version": checker.dependency.version
            },
            dependency: checker.dependency
          )
        )
      end

      sig do
        params(
          dependency: Dependabot::Dependency,
          checker: Dependabot::UpdateCheckers::Base,
          group: Dependabot::DependencyGroup
        ).void
      end
      def note_security_update_ignored(dependency, checker, group)
        return note_security_update_not_needed(dependency) unless security_update_required?(dependency, checker)

        Dependabot.logger.info(
          "All versions ignored for #{dependency.name} in group #{group.name} but security advisories exist"
        )
        note_security_update_failure(
          dependency,
          Dependabot::Service::ErrorRecord.new(
            error_type: "all_versions_ignored",
            error_details: { "dependency-name": checker.dependency.name },
            dependency: nil
          )
        )
      end

      sig do
        params(
          dependency: Dependabot::Dependency,
          failure: Dependabot::Service::ErrorRecord
        ).void
      end
      def note_security_update_failure(dependency, failure)
        # The first directory to fail wins: a job reports one outcome per dependency.
        security_update_failures[dependency.name.downcase] ||= failure
      end

      # The single job-scoped report of why a security update failed. `record_update_job_error`
      # marks the whole job as failed, so it must not be called while compiling an individual
      # directory: a dependency that cannot be updated in one directory may still be updated in
      # another, as happens routinely in multi-directory groups.
      sig { params(dependency_name: String).void }
      def report_security_update_failure(dependency_name)
        failure = security_update_failures[dependency_name.downcase]
        return unless failure

        service.record_update_job_error(
          error_type: failure.error_type,
          error_details: failure.error_details,
          dependency: failure.dependency
        )
      end

      # Group dependencies that no directory managed to update.
      sig do
        params(dependency_change: T.nilable(Dependabot::DependencyChange))
          .returns(T::Array[Dependabot::Dependency])
      end
      def failed_security_update_dependencies(dependency_change)
        return [] unless job.security_updates_only?

        # Names are compared case-insensitively: Gradle, Maven and NuGet names are
        # case-insensitive, and advisories often disagree with the manifest on casing.
        updated_names = (dependency_change&.updated_dependencies || []).map { |dep| dep.name.downcase }

        group.dependencies
             .uniq { |dependency| dependency.name.downcase }
             .reject { |dependency| updated_names.include?(dependency.name.downcase) }
             .reject { |dependency| resolved_by_removal?(dependency) }
             .reject { |dependency| deferred_to_individual_update?(dependency) }
      end

      # A later update can reintroduce a dependency an earlier one removed, so only names still
      # absent from the final files count as resolved.
      sig { params(final_files: T::Array[Dependabot::DependencyFile], removed_names: T::Set[String]).void }
      def confirm_removals_in_final_files(final_files, removed_names)
        return if removed_names.empty?

        present = dependency_file_parser(final_files).parse.to_set { |dependency| dependency.name.downcase }
        removed_names.delete_if { |name| present.include?(name) }
      end

      sig { params(removed_names: T::Set[String], original_dependencies: T::Array[Dependabot::Dependency]).void }
      def log_resolved_by_removal(removed_names, original_dependencies)
        removed_names.each do |name|
          version = original_dependencies.find { |dependency| dependency.name.casecmp?(name) }&.version
          Dependabot.logger.info(
            "Security update for #{name} #{version} resolved: removed from the dependency files " \
            "by another update in group '#{group.name}'"
          )
        end
      end

      sig do
        params(
          dependency: Dependabot::Dependency,
          checker: Dependabot::UpdateCheckers::Base,
          group: Dependabot::DependencyGroup
        ).void
      end
      def note_semver_rejected(dependency, checker, group)
        return if group.group_by_dependency_name?
        return unless job.security_updates_only?

        # Nothing newer exists, so no individual update will run to report the still-vulnerable dependency.
        return note_security_update_not_found(dependency, checker, group) if checker.up_to_date?

        # An individual update that cannot be resolved only logs, so diagnose it here.
        if requirements_to_unlock(checker) == :update_not_possible
          Dependabot.logger.info("No update possible for #{dependency.name} #{dependency.version}")
          return note_security_update_not_possible(dependency, checker, group)
        end

        semver_rejected_dependency_names << dependency.name.downcase
        Dependabot.logger.info(
          "Security update for #{dependency.name} #{dependency.version} not grouped: latest version " \
          "#{checker.latest_version} is outside the update-types #{group.update_types.inspect} " \
          "of group '#{group.name}'; leaving it to an individual update"
        )
      end

      # A dependency rejected by the group's update-types rules is updated individually, so only
      # that update can fail it, unless a directory already diagnosed a concrete failure.
      sig { params(dependency: Dependabot::Dependency).returns(T::Boolean) }
      def deferred_to_individual_update?(dependency)
        name = dependency.name.downcase
        semver_rejected_dependency_names.include?(name) && !security_update_failures.key?(name)
      end

      # A removed dependency is resolved unless a directory diagnosed a concrete failure for it.
      sig { params(dependency: Dependabot::Dependency).returns(T::Boolean) }
      def resolved_by_removal?(dependency)
        name = dependency.name.downcase
        removed_dependency_names.include?(name) && !security_update_failures.key?(name)
      end

      sig { params(dependency_change: T.nilable(Dependabot::DependencyChange)).void }
      def report_security_update_failures(dependency_change)
        failed_security_update_dependencies(dependency_change).each do |dependency|
          report_security_update_failure(dependency.name)
        end
      end

      # Both the requested dependencies and the snapshot span every directory, so this is a
      # job-scoped check and must not run inside the per-directory compile.
      sig { void }
      def report_missing_job_dependencies
        # Dependencies may have changed since the original PR was opened.
        return if job.updating_a_pull_request?

        requested = (job.dependencies || []).uniq(&:downcase)
        return if requested.empty?

        known_names = dependency_snapshot.all_dependencies.to_set { |dependency| dependency.name.downcase }
        missing_dependencies = requested.reject { |name| known_names.include?(name.downcase) }

        # Only a job with nothing at all to work on is a failure. Reporting when some
        # requested dependencies resolved would fail a job that still opens a valid PR,
        # and matches how CreateSecurityUpdatePullRequest treats an empty target set.
        return unless missing_dependencies.length == requested.length

        error_handler.handle_job_error(
          error: Dependabot::DependencyNotFound.new(
            "Job dependencies not found in the dependency snapshot: #{missing_dependencies.join(', ')}"
          )
        )
      end
    end
  end
end
