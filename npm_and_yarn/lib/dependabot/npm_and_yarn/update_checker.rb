# typed: strict
# frozen_string_literal: true

require "dependabot/git_commit_checker"
require "dependabot/requirements_update_strategy"
require "dependabot/shared_helpers"
require "dependabot/npm_and_yarn/helpers"
require "dependabot/npm_and_yarn/package_manager"
require "dependabot/update_checkers"
require "dependabot/update_checkers/base"

module Dependabot
  module NpmAndYarn
    class UpdateChecker < Dependabot::UpdateCheckers::Base # rubocop:disable Metrics/ClassLength
      extend T::Sig

      Audit = Dependabot::UpdateCheckers::VulnerabilityAudit
      FixUpdate = Dependabot::UpdateCheckers::VulnerabilityAudit::FixUpdate
      LatestVersionDetails = T.type_alias { T::Hash[Symbol, T.nilable(T.any(String, Gem::Version))] }

      require_relative "update_checker/requirements_updater"
      require_relative "update_checker/library_detector"
      require_relative "update_checker/latest_version_finder"
      require_relative "update_checker/version_resolver"
      require_relative "update_checker/subdependency_version_resolver"
      require_relative "update_checker/conflicting_dependency_resolver"
      require_relative "update_checker/vulnerability_auditor"

      sig do
        params(
          dependency: Dependabot::Dependency,
          dependency_files: T::Array[Dependabot::DependencyFile],
          credentials: T::Array[Dependabot::Credential],
          repo_contents_path: T.nilable(String),
          ignored_versions: T::Array[String],
          raise_on_ignored: T::Boolean,
          security_advisories: T::Array[Dependabot::SecurityAdvisory],
          requirements_update_strategy: T.nilable(Dependabot::RequirementsUpdateStrategy),
          dependency_group: T.nilable(Dependabot::DependencyGroup),
          update_cooldown: T.nilable(Dependabot::Package::ReleaseCooldownOptions),
          options: T::Hash[Symbol, T.anything]
        )
          .void
      end
      def initialize( # rubocop:disable Metrics/AbcSize
        dependency:,
        dependency_files:,
        credentials:,
        repo_contents_path: nil,
        ignored_versions: [],
        raise_on_ignored: false,
        security_advisories: [],
        requirements_update_strategy: nil,
        dependency_group: nil,
        update_cooldown: nil,
        options: {}
      )
        @latest_version = T.let(nil, T.nilable(T.any(String, Gem::Version)))
        @latest_resolvable_version = T.let(nil, T.nilable(T.any(String, Dependabot::Version)))
        @updated_requirements = T.let(nil, T.nilable(T::Array[Dependabot::DependencyRequirement]))
        @vulnerability_audit = T.let(nil, T.nilable(Audit))
        @vulnerable_versions = T.let(nil, T.nilable(T::Array[T.any(String, Gem::Version)]))

        @latest_version_for_git_dependency = T.let(nil, T.nilable(T.any(String, Gem::Version)))
        @latest_released_version = T.let(nil, T.nilable(Gem::Version))
        @latest_version_details = T.let(nil, T.nilable(LatestVersionDetails))
        @latest_version_finder = T.let(nil, T.nilable(PackageLatestVersionFinder))
        @version_resolver = T.let(nil, T.nilable(VersionResolver))
        @subdependency_version_resolver = T.let(nil, T.nilable(SubdependencyVersionResolver))
        @library = T.let(nil, T.nilable(T::Boolean))
        @package_json = T.let(nil, T.nilable(Dependabot::DependencyFile))
        @git_commit_checker = T.let(nil, T.nilable(Dependabot::GitCommitChecker))
        super
        Helpers.dependency_files = dependency_files
        Helpers.credentials = credentials
        Helpers.activate_npm_version_selector(dependency_files)
        apply_npmrc_min_release_age
        # Native per-version exemptions must not erase Dependabot's own cooldown.
        @selection_cooldown = T.let(@update_cooldown, T.nilable(Dependabot::Package::ReleaseCooldownOptions))
        apply_pnpm_minimum_release_age
      end

      sig { returns(T::Boolean) }
      def up_to_date?
        return false if security_update? &&
                        dependency.version &&
                        version_class.correct?(dependency.version) &&
                        vulnerable_versions.any? &&
                        !vulnerable_versions.include?(current_version)

        super
      end

      sig { returns(T::Boolean) }
      def vulnerable?
        super || vulnerable_versions.any?
      end

      sig { override.returns(T.nilable(T.any(String, Gem::Version))) }
      def latest_version
        @latest_version ||=
          if git_dependency?
            latest_version_for_git_dependency
          else
            latest_version_details.fetch(:version)
          end
      end

      sig { override.returns(T.nilable(T.any(String, Gem::Version))) }
      def latest_resolvable_version
        return unless latest_version

        @latest_resolvable_version ||=
          if dependency.top_level?
            T.cast(
              version_resolver.latest_resolvable_version,
              T.nilable(T.any(String, Dependabot::Version))
            )
          else
            # If the dependency is indirect its version is constrained  by the
            # requirements placed on it by dependencies lower down the tree
            T.cast(
              subdependency_version_resolver.latest_resolvable_version,
              T.nilable(T.any(String, Dependabot::Version))
            )
          end
      end

      sig { override.returns(T.nilable(Dependabot::Version)) }
      def lowest_security_fix_version
        # This will require a full unlock to update multiple top level ancestors.
        return if vulnerability_audit.fix_available && vulnerability_audit.top_level_ancestors.count > 1

        latest_version_finder.lowest_security_fix_version
      end

      sig { override.returns(T.nilable(Dependabot::Version)) }
      def lowest_resolvable_security_fix_version
        raise "Dependency not vulnerable!" unless vulnerable?

        # NOTE: Currently, we don't resolve transitive/sub-dependencies as
        # npm/yarn don't provide any control over updating to a specific
        # sub-dependency version.

        # Return nil for vulnerable transitive dependencies if there are conflicting dependencies.
        # This helps catch errors in such cases.
        return nil if !dependency.top_level? && conflicting_dependencies.any?

        # For transitive dependencies without conflicts, return the latest resolvable transitive
        # security fix version that does not require unlocking other dependencies.
        return latest_resolvable_transitive_security_fix_version_with_no_unlock unless dependency.top_level?

        # For top-level dependencies, return the lowest security fix version.
        # TODO: Consider checking resolvability here in the future.
        lowest_security_fix_version
      end

      sig { override.returns(T.nilable(T.any(String, Dependabot::Version))) }
      def latest_resolvable_version_with_no_unlock
        unless dependency.top_level?
          return T.cast(latest_resolvable_version, T.nilable(T.any(String, Dependabot::Version)))
        end

        return latest_resolvable_version_with_no_unlock_for_git_dependency if git_dependency?

        latest_version_finder.latest_version_with_no_unlock
      end

      sig do
        params(updated_version: T.any(String, Gem::Version))
          .returns(T.nilable(T.any(String, Gem::Version)))
      end
      def latest_resolvable_previous_version(updated_version)
        version_resolver.latest_resolvable_previous_version(updated_version)
      end

      sig { override.returns(T::Array[Dependabot::DependencyRequirement]) }
      def updated_requirements
        resolvable_version =
          if preferred_resolvable_version.is_a?(version_class)
            preferred_resolvable_version.to_s
          elsif preferred_resolvable_version.nil?
            nil
          else
            # If the preferred_resolvable_version came back as anything other
            # than a version class or `nil` it must be because this is a git
            # dependency, for which we don't check resolvability.
            latest_version_details[:version]&.to_s
          end

        @updated_requirements ||=
          RequirementsUpdater.new(
            requirements: dependency.requirements,
            updated_source: updated_source,
            latest_resolvable_version: resolvable_version,
            update_strategy: update_strategy_for(dependency)
          ).updated_requirements
      end

      sig { returns(T::Boolean) }
      def requirements_unlocked_or_can_be?
        !requirements_update_strategy&.lockfile_only?
      end

      sig { returns(T.nilable(Dependabot::RequirementsUpdateStrategy)) }
      def requirements_update_strategy
        # If passed in as an option (in the base class) honour that option
        return @requirements_update_strategy if @requirements_update_strategy

        # Otherwise, widen ranges for libraries and bump versions for apps
        library? ? RequirementsUpdateStrategy::WidenRanges : RequirementsUpdateStrategy::BumpVersions
      end

      sig { override.returns(T::Array[Dependabot::UpdateCheckers::Conflict]) }
      def conflicting_dependencies
        conflicts = ConflictingDependencyResolver.new(
          dependency_files: dependency_files,
          credentials: credentials
        ).conflicting_dependencies(
          dependency: dependency,
          target_version: lowest_security_fix_version,
          affected_versions: affected_lockfile_versions
        )
        return conflicts unless vulnerability_audit_performed?

        audit = vulnerability_audit
        vulnerable = !audit.fix_available && audit.explanation ? [audit.to_h] : []

        conflicts + vulnerable
      end

      private

      sig { returns(T::Boolean) }
      def vulnerability_audit_performed?
        !!defined?(@vulnerability_audit)
      end

      sig { returns(Audit) }
      def vulnerability_audit
        @vulnerability_audit ||=
          VulnerabilityAuditor.new(
            dependency_files: dependency_files,
            credentials: credentials
          ).audit(
            dependency: dependency,
            security_advisories: security_advisories
          )
      end

      # Locked versions that conflict analysis should treat as the instances
      # being updated. A lockfile can hold several vulnerable majors of the
      # same package (e.g. 1.x, 2.x and 5.x); only instances in the current
      # version's release line or the target's release line are being updated,
      # so the others are left out.
      sig { returns(T::Array[String]) }
      def affected_lockfile_versions
        versions = vulnerable_versions.map(&:to_s).uniq
        return dependency.all_versions.map(&:to_s).uniq if versions.empty?

        target = lowest_security_fix_version
        return versions unless target && version_class.correct?(target)

        lines = [target, dependency.version].compact.select { |v| version_class.correct?(v) }
        same_line = versions.select { |v| lines.any? { |line| same_release_line?(v, line) } }
        same_line.any? ? same_line : versions
      end

      sig { params(version: String, target: T.any(String, Gem::Version)).returns(T::Boolean) }
      def same_release_line?(version, target)
        return false unless version_class.correct?(version)

        segments = version_class.new(version).segments
        target_segments = version_class.new(target).segments
        return false unless segments[0] == target_segments[0]

        target_segments[0] != 0 || segments[1] == target_segments[1]
      end

      sig { returns(T::Array[T.any(String, Gem::Version)]) }
      def vulnerable_versions
        @vulnerable_versions ||=
          begin
            all_versions = dependency.all_versions
                                     .filter_map { |v| version_class.new(v) if version_class.correct?(v) }

            all_versions.select do |v|
              security_advisories.any? { |advisory| advisory.vulnerable?(v) }
            end
          end
      end

      sig { override.returns(T::Boolean) }
      def latest_version_resolvable_with_full_unlock?
        return false unless latest_version

        return version_resolver.latest_version_resolvable_with_full_unlock? if dependency.top_level?

        return false unless security_advisories.any?

        vulnerability_audit.fix_available
      end

      sig { override.returns(T::Array[Dependabot::Dependency]) }
      def updated_dependencies_after_full_unlock
        return conflicting_updated_dependencies if security_advisories.any? && vulnerability_audit.fix_available

        T.must(version_resolver.dependency_updates_from_full_unlock)
         .map { |update| build_updated_dependency(**update) }
      end

      # rubocop:disable Metrics/AbcSize
      sig { returns(T::Array[Dependabot::Dependency]) }
      def conflicting_updated_dependencies
        top_level_dependencies = top_level_dependency_lookup

        updated_deps = vulnerability_audit.fix_updates.filter_map do |update|
          next log_skipped_fix_update(update) if update.target_version == update.current_version

          dependency_name = update.dependency_name
          requirements = requirements_for_update(top_level_dependencies, update)

          build_updated_dependency(
            dependency: Dependency.new(
              name: dependency_name,
              package_manager: "npm_and_yarn",
              requirements: requirements
            ),
            version: update.target_version,
            previous_version: update.current_version
          )
        end
        # rubocop:enable Metrics/AbcSize

        # We don't need to directly update the target dependency if it will
        # be updated as a side effect of updating the parent. However, we need
        # to include it so it's described in the PR and we'll pass validation
        # that this dependency is at a non-vulnerable version.
        if updated_deps.none? { |dep| dep.name == dependency.name }
          target_version = vulnerability_audit.target_version
          updated_deps << build_updated_dependency(
            dependency: dependency,
            version: target_version,
            previous_version: dependency.version,
            removed: target_version.nil?,
            # Mark as information_only only when a parent update exists
            metadata: updated_deps.any? ? { information_only: true } : {}
          )
        end

        # Target dependency should be first in the result to support rebases
        updated_deps.select { |dep| dep.name == dependency.name } +
          updated_deps.reject { |dep| dep.name == dependency.name }
      end

      sig { params(update: FixUpdate).returns(NilClass) }
      def log_skipped_fix_update(update)
        Dependabot.logger.info(
          "#{update.dependency_name} is already at the target version " \
          "(#{update.current_version}), no update needed"
        )
        nil
      end

      sig do
        params(
          top_level_dependencies: T::Hash[String, Dependabot::Dependency],
          update: FixUpdate
        ).returns(T::Array[Dependabot::DependencyRequirement])
      end
      def requirements_for_update(top_level_dependencies, update)
        dependency_name = update.dependency_name
        if top_level_dependencies[dependency_name]&.version == update.current_version
          top_level_dependencies[dependency_name]&.requirements || []
        else
          []
        end
      end

      sig { returns(T::Hash[String, Dependabot::Dependency]) }
      def top_level_dependency_lookup
        top_level_dependencies = FileParser.new(
          dependency_files: dependency_files,
          credentials: credentials,
          source: nil
        ).parse.select(&:top_level?)

        top_level_dependencies.to_h { |dep| [dep.name, dep] }
      end

      # A minor floor relies on the lockfile to record the patch, and would still admit the vulnerable version after a
      # security fix, so without a lockfile or for a vulnerable dependency the floor is raised to the exact version.
      sig { params(dep: Dependabot::Dependency).returns(Dependabot::RequirementsUpdateStrategy) }
      def update_strategy_for(dep)
        strategy = T.must(requirements_update_strategy)
        return strategy unless strategy == RequirementsUpdateStrategy::BumpVersionsMinorFloor
        return strategy if dep.version && !vulnerable?

        RequirementsUpdateStrategy::BumpVersions
      end

      sig do
        params(
          dependency: Dependabot::Dependency,
          version: T.nilable(T.any(String, Gem::Version)),
          previous_version: T.nilable(T.any(String, Gem::Version)),
          removed: T::Boolean,
          metadata: Dependabot::Dependency::Metadata
        ).returns(Dependabot::Dependency)
      end
      def build_updated_dependency(dependency:, version:, previous_version:, removed: false, metadata: {})
        new_version = version.to_s unless removed

        Dependency.new(
          name: dependency.name,
          version: new_version,
          requirements: RequirementsUpdater.new(
            requirements: dependency.requirements,
            updated_source: dependency == self.dependency ? updated_source : original_source(dependency),
            latest_resolvable_version: new_version,
            update_strategy: update_strategy_for(dependency)
          ).updated_requirements,
          previous_version: previous_version&.to_s,
          previous_requirements: dependency.requirements,
          package_manager: dependency.package_manager,
          removed: removed,
          metadata: metadata
        )
      end

      sig { returns(T.nilable(Dependabot::Version)) }
      def latest_resolvable_transitive_security_fix_version_with_no_unlock
        versions = T.let([], T::Array[Gem::Version])

        latest = latest_released_version
        versions.push(latest) if latest

        fix_possible = Dependabot::UpdateCheckers::VersionFilters.filter_vulnerable_versions(
          versions,
          security_advisories
        ).any?
        return nil unless fix_possible

        T.cast(latest_resolvable_version, T.nilable(Dependabot::Version))
      end

      sig { returns(T.nilable(T.any(String, Dependabot::Version))) }
      def latest_resolvable_version_with_no_unlock_for_git_dependency
        reqs = dependency.requirements.filter_map do |r|
          requirement = r.requirement_string
          next if requirement.nil?

          requirement_class.requirements_array(requirement)
        end

        current_version =
          if existing_version_is_sha? ||
             !version_class.correct?(dependency.version)
            dependency.version
          else
            version_class.new(dependency.version)
          end

        return current_version if git_commit_checker.pinned?

        # TODO: Really we should get a tag that satisfies the semver req
        return current_version if reqs.any?

        git_commit_checker.head_commit_for_current_branch
      end

      sig { returns(T.nilable(T.any(String, Gem::Version))) }
      def latest_version_for_git_dependency
        @latest_version_for_git_dependency ||=
          if version_class.correct?(dependency.version)
            version = latest_git_version_details[:version]
            version && version_class.new(version)
          else
            latest_git_version_details[:sha]
          end
      end

      sig { returns(T.nilable(Gem::Version)) }
      def latest_released_version
        @latest_released_version ||=
          latest_version_finder.latest_version_from_registry
      end

      sig { returns(LatestVersionDetails) }
      def latest_version_details
        @latest_version_details ||=
          if git_dependency?
            latest_git_version_details
          else
            { version: latest_released_version }
          end
      end

      sig { returns(PackageLatestVersionFinder) }
      def latest_version_finder
        @latest_version_finder ||= PackageLatestVersionFinder.new(
          dependency: dependency,
          credentials: credentials,
          dependency_files: dependency_files,
          ignored_versions: ignored_versions,
          raise_on_ignored: raise_on_ignored,
          security_advisories: security_advisories,
          security_updates_only: security_update?,
          cooldown_options: @selection_cooldown
        )
      end

      sig { returns(VersionResolver) }
      def version_resolver
        @version_resolver ||=
          VersionResolver.new(
            dependency: dependency,
            credentials: credentials,
            dependency_files: dependency_files,
            latest_allowable_version: latest_version,
            latest_version_finder: latest_version_finder,
            repo_contents_path: repo_contents_path,
            dependency_group: dependency_group,
            raise_on_ignored: raise_on_ignored,
            security_updates_only: security_update?,
            update_cooldown: @selection_cooldown
          )
      end

      sig { returns(SubdependencyVersionResolver) }
      def subdependency_version_resolver
        @subdependency_version_resolver ||=
          SubdependencyVersionResolver.new(
            dependency: dependency,
            credentials: credentials,
            dependency_files: dependency_files,
            ignored_versions: ignored_versions,
            latest_allowable_version: latest_version,
            repo_contents_path: repo_contents_path,
            security_advisories: security_advisories
          )
      end

      sig { returns(T::Boolean) }
      def git_dependency?
        git_commit_checker.git_dependency?
      end

      sig { returns(T::Hash[Symbol, T.nilable(String)]) }
      def latest_git_version_details
        semver_req =
          dependency.requirements
                    .find { |req| req.source_string("type") == "git" }
                    &.requirement_string

        # If there was a semver requirement provided or the dependency was
        # pinned to a version, look for the latest tag
        if semver_req || git_commit_checker.pinned_ref_looks_like_version?
          latest_tag = git_commit_checker.local_tag_for_latest_version(update_cooldown)
          return {
            sha: latest_tag&.commit_sha,
            version: latest_tag&.tag&.gsub(/^[^\d]*/, "")
          }
        end

        # Otherwise, if the gem isn't pinned, the latest version is just the
        # latest commit for the specified branch.
        return { sha: git_commit_checker.head_commit_for_current_branch } unless git_commit_checker.pinned?

        # If the dependency is pinned to a tag that doesn't look like a
        # version then there's nothing we can do.
        { sha: dependency.version }
      end

      sig { returns(T.nilable(Dependabot::DependencyRequirement::ObjectHash)) }
      def updated_source
        # Never need to update source, unless a git_dependency
        return dependency_source_details unless git_dependency?

        # Update the git tag if updating a pinned version
        if git_commit_checker.pinned_ref_looks_like_version? &&
           !git_commit_checker.local_tag_for_latest_version(update_cooldown).nil?
          new_tag = git_commit_checker.local_tag_for_latest_version(update_cooldown)
          return dependency_source_details&.merge(ref: new_tag&.tag)
        end

        # Otherwise return the original source
        dependency_source_details
      end

      sig { returns(T::Boolean) }
      def library?
        return true unless dependency.version
        return true if dependency_files.any? { |f| f.name == "lerna.json" }

        @library =
          LibraryDetector.new(
            package_json_file: T.must(package_json),
            credentials: credentials,
            dependency_files: dependency_files
          ).library?
      end

      sig { returns(T::Boolean) }
      def security_update?
        security_advisories.any?
      end

      sig { returns(T.nilable(Dependabot::DependencyRequirement::ObjectHash)) }
      def dependency_source_details
        original_source(dependency)
      end

      sig do
        params(updated_dependency: Dependabot::Dependency)
          .returns(T.nilable(Dependabot::DependencyRequirement::ObjectHash))
      end
      def original_source(updated_dependency)
        sources =
          updated_dependency
          .requirements.map(&:source_hash)
          .uniq.compact
          .sort_by do |source|
            Package::RegistryFinder.central_registry?(T.cast(source[:url], String)) ? 1 : 0
          end

        sources.first
      end

      # Reads `min-release-age` from .npmrc and applies it as a floor for every
      # cooldown field: the higher of `min-release-age` and the dependabot.yml
      # cooldown wins. npm enforces this constraint at install time, so any version
      # younger than the threshold will cause `npm install` to fail. Include/exclude
      # patterns are always dropped because npm applies min-release-age globally with
      # no per-package filtering.
      sig { void }
      def apply_npmrc_min_release_age
        return if Helpers.pnpm_project?(dependency_files)

        npmrc_days = npmrc_min_release_age_days
        return unless npmrc_days&.positive?

        # Security fixes must not be blocked by a release-age gate the user
        # configured for regular updates. npm install/update is invoked with
        # --min-release-age=0 for security updates, so the cooldown floor would
        # only filter out the security fix version at selection time.
        if security_update?
          Dependabot.logger.info(
            ".npmrc min-release-age (#{npmrc_days} days) is bypassed for this security update."
          )
          return
        end

        existing = @update_cooldown
        if existing.nil?
          Dependabot.logger.info(
            ".npmrc min-release-age (#{npmrc_days} days) is applied as the cooldown because " \
            "no dependabot.yml cooldown is configured."
          )
        else
          log_npmrc_cooldown_conflicts(existing, npmrc_days)
        end
        @update_cooldown = Helpers.cooldown_with_native_release_age(existing, npmrc_days)
      end

      # Applies a repo's own pnpm `minimumReleaseAge` (minutes, in pnpm-workspace.yaml) as a floor for every
      # cooldown field, so Dependabot does not pick a version that pnpm's own gate then refuses (strict mode
      # fails the update) or admits only by adding it to `minimumReleaseAgeExclude` (non-strict mode). The higher
      # of the native window and the dependabot.yml cooldown wins, except for native exemptions.
      # Like the npm floor, it is not applied to security updates.
      sig { void }
      def apply_pnpm_minimum_release_age
        minutes = pnpm_minimum_release_age_minutes
        return unless minutes&.positive?

        # Cooldown fields are whole days, so round up rather than admit a version younger than the window
        days = (minutes.to_f / Helpers::MINUTES_PER_DAY).ceil
        if security_update?
          Dependabot.logger.info(
            "pnpm-workspace.yaml minimumReleaseAge (#{minutes} minutes, #{days} days) is bypassed " \
            "for this security update."
          )
          return
        end

        existing = @update_cooldown
        if existing.nil?
          Dependabot.logger.info(
            "pnpm-workspace.yaml minimumReleaseAge (#{minutes} minutes, #{days} days) is applied as the cooldown " \
            "because no dependabot.yml cooldown is configured."
          )
        else
          log_pnpm_cooldown_floor(existing, minutes, days)
        end

        @update_cooldown = Helpers.cooldown_with_native_release_age(existing, days)
      end

      # Package-wide exemptions apply here; version exemptions are evaluated by the latest-version finder.
      sig { returns(T.nilable(Integer)) }
      def pnpm_minimum_release_age_minutes
        Helpers.pnpm_release_age_policies(dependency_files)
               .reject { |policy| policy.excluded?(dependency.name) }
               .map(&:minutes).max
      end

      sig { params(existing: Dependabot::Package::ReleaseCooldownOptions, minutes: Integer, days: Integer).void }
      def log_pnpm_cooldown_floor(existing, minutes, days)
        if existing.include.any? || existing.exclude.any?
          Dependabot.logger.warn(
            "pnpm-workspace.yaml minimumReleaseAge applies independently of dependabot.yml cooldown " \
            "include/exclude patterns; native minimumReleaseAgeExclude exemptions are preserved."
          )
        end

        all_days = [existing.default_days, existing.semver_major_days,
                    existing.semver_minor_days, existing.semver_patch_days]
        unless all_days.any? { |configured| configured < days }
          Dependabot.logger.info(
            "pnpm-workspace.yaml minimumReleaseAge (#{minutes} minutes, #{days} days) is already satisfied by all " \
            "dependabot.yml update_cooldown values; the dependabot.yml cooldown is used."
          )
          return
        end

        Dependabot.logger.warn(
          "pnpm-workspace.yaml minimumReleaseAge (#{minutes} minutes, #{days} days) acts as a minimum floor for " \
          "every dependabot.yml update_cooldown value."
        )
        log_pnpm_cooldown_overrides(existing, minutes, days)
      end

      sig { params(existing: Dependabot::Package::ReleaseCooldownOptions, minutes: Integer, days: Integer).void }
      def log_pnpm_cooldown_overrides(existing, minutes, days)
        {
          default_days: existing.default_days,
          semver_major_days: existing.semver_major_days,
          semver_minor_days: existing.semver_minor_days,
          semver_patch_days: existing.semver_patch_days
        }.each do |field, configured_days|
          next unless configured_days < days

          Dependabot.logger.warn(
            "pnpm-workspace.yaml minimumReleaseAge (#{minutes} minutes, #{days} days) overrides dependabot.yml " \
            "#{field} (#{configured_days} days) because it would cause pnpm to reject the selected version."
          )
        end
      end

      sig do
        params(
          existing: Dependabot::Package::ReleaseCooldownOptions,
          npmrc_days: Integer
        ).void
      end
      def log_npmrc_cooldown_conflicts(existing, npmrc_days)
        if existing.include.any? || existing.exclude.any?
          Dependabot.logger.warn(
            ".npmrc min-release-age does not support include/exclude patterns; " \
            "dropping dependabot.yml update_cooldown include/exclude configuration."
          )
        end

        all_days = [existing.default_days, existing.semver_major_days,
                    existing.semver_minor_days, existing.semver_patch_days]
        unless all_days.any? { |days| days < npmrc_days }
          Dependabot.logger.info(
            ".npmrc min-release-age (#{npmrc_days} days) is already satisfied by all " \
            "dependabot.yml update_cooldown values; the dependabot.yml cooldown is used."
          )
          return
        end

        Dependabot.logger.warn(
          ".npmrc min-release-age (#{npmrc_days} days) conflicts with dependabot.yml update_cooldown " \
          "(default_days: #{existing.default_days}); it acts as a minimum floor for all cooldown values."
        )
        { semver_major_days: existing.semver_major_days,
          semver_minor_days: existing.semver_minor_days,
          semver_patch_days: existing.semver_patch_days }.each do |field, configured_days|
          next unless configured_days < npmrc_days

          Dependabot.logger.warn(
            ".npmrc min-release-age (#{npmrc_days} days) overrides dependabot.yml #{field} " \
            "(#{configured_days} days) because it would cause npm install to fail."
          )
        end
      end

      # Resolves each .npmrc with the same parsing as the lockfile updater (the last matching
      # line wins) and keeps the largest numeric value across files, so the version chosen
      # here is never younger than a gate npm can enforce. A non-numeric value only discards
      # that file's gate: it must not hide a numeric gate set in another file. (The updater
      # instead treats such a value as an unreadable gate it must never override.)
      sig { returns(T.nilable(Integer)) }
      def npmrc_min_release_age_days
        configured = Helpers.max_numeric_configured_release_age(
          dependency_files, [Helpers::NPMRC_MIN_RELEASE_AGE_SETTING]
        )

        if configured.nil?
          Dependabot.logger.debug("No numeric min-release-age found in any .npmrc file.")
          return nil
        end

        Dependabot.logger.debug("Found min-release-age=#{configured} days in .npmrc.")
        configured
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def package_json
        @package_json ||=
          dependency_files.find { |f| f.name == "package.json" }
      end

      sig { returns(Dependabot::GitCommitChecker) }
      def git_commit_checker
        @git_commit_checker ||=
          GitCommitChecker.new(
            dependency: dependency,
            credentials: credentials,
            ignored_versions: ignored_versions,
            raise_on_ignored: raise_on_ignored
          )
      end
    end
  end
end

Dependabot::UpdateCheckers
  .register("npm_and_yarn", Dependabot::NpmAndYarn::UpdateChecker)
