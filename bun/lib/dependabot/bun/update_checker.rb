# typed: strong
# frozen_string_literal: true

require "dependabot/git_commit_checker"
require "dependabot/requirements_update_strategy"
require "dependabot/shared_helpers"
require "dependabot/update_checkers"
require "dependabot/update_checkers/base"

module Dependabot
  module Bun
    class UpdateChecker < Dependabot::UpdateCheckers::Base # rubocop:disable Metrics/ClassLength
      extend T::Sig

      Audit = Dependabot::UpdateCheckers::VulnerabilityAudit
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
        @vulnerability_auditor = T.let(nil, T.nilable(VulnerabilityAuditor))
        @vulnerability_audit = T.let(nil, T.nilable(Audit))
        @vulnerable_versions = T.let(nil, T.nilable(T::Array[T.any(String, Gem::Version)]))
        @refresh_fixes_dependency = T.let(nil, T.nilable(T::Boolean))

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

        return if dependency.top_level? && audit_required?

        # Try the installed ranges before looking up or installing parent releases.
        unless dependency.top_level?
          return if !security_lockfile && conflicting_dependencies.any?

          return latest_resolvable_transitive_security_fix_version_with_no_unlock
        end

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
        # The newest version in range can still be affected, or belong to an unaffected copy.
        return if audit_required? && vulnerable?

        latest_version_finder.latest_version_with_no_unlock
      end

      sig do
        params(updated_version: T.any(String, Gem::Version))
          .returns(T.nilable(T.any(String, Gem::Version)))
      end
      def latest_resolvable_previous_version(updated_version)
        affected = vulnerable_copy unless dependency.top_level?
        return affected.version if affected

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
            update_strategy: T.must(requirements_update_strategy)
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
        if audit_required?
          audit = vulnerability_audit
          return audit.explanation ? [audit.to_h] : []
        end

        conflicts = ConflictingDependencyResolver.new(
          dependency_files: dependency_files,
          credentials: credentials
        ).conflicting_dependencies(
          dependency: dependency,
          target_version: lowest_security_fix_version
        )
        return conflicts unless vulnerability_audit_performed?

        audit = vulnerability_audit
        vulnerable = !audit.fix_available && audit.explanation ? [audit.to_h] : []

        conflicts + vulnerable
      end

      sig { params(requirements_to_unlock: T.nilable(Symbol)).returns(T::Boolean) }
      def can_update?(requirements_to_unlock:)
        return false if held_by_root_override? && !audit_required?

        super || lockfile_fix?(requirements_to_unlock)
      end

      sig { override.params(requirements_to_unlock: T.nilable(Symbol)).returns(T::Array[Dependency]) }
      def updated_dependencies(requirements_to_unlock:)
        return conflicting_updated_dependencies if lockfile_fix?(requirements_to_unlock)

        updates = super
        return updates unless vulnerable? && security_lockfile
        return updates if requirements_to_unlock == :all && audit_required?

        update = updates.find { |dep| dep.name == dependency.name }
        return updates unless update

        expected = dependency.top_level? ? expected_direct_version(update) : expected_indirect_versions
        update.metadata.merge!(bun_security_dependency: dependency.name, **expected) if expected
        updates
      end

      private

      # The file updater can't tell this strategy from an update within the declared range.
      sig { returns(Dependency) }
      def updated_dependency_without_unlock
        update = super
        update.metadata[:bun_lockfile_only] = true unless requirements_unlocked_or_can_be?
        update
      end

      sig { returns(T::Boolean) }
      def vulnerability_audit_performed?
        !!defined?(@vulnerability_audit)
      end

      sig { returns(Audit) }
      def vulnerability_audit
        @vulnerability_audit ||= vulnerability_auditor.audit
      end

      sig { returns(VulnerabilityAuditor) }
      def vulnerability_auditor
        @vulnerability_auditor ||=
          VulnerabilityAuditor.new(
            dependency: vulnerable_copy || dependency,
            dependency_files: dependency_files,
            credentials: credentials,
            security_advisories: security_advisories,
            repo_contents_path: repo_contents_path,
            update_strategy: T.must(requirements_update_strategy),
            ignored: ignore_requirements
          )
      end

      sig { returns(T.nilable(Dependabot::Dependency::Metadata)) }
      def expected_indirect_versions
        versions = subdependency_version_resolver.resolved_versions
        { bun_security_versions: versions } if versions
      end

      # Refreshing the lockfile can fix or remove the affected child without
      # giving the base checker a newer version of this dependency to compare.
      sig { params(unlock: T.nilable(Symbol)).returns(T::Boolean) }
      def lockfile_fix?(unlock)
        return false unless %i(none own).include?(unlock) && audit_required? && vulnerable?
        return false if ignore_requirements.include?(requirement_class.new(">= 0"))
        return false if refresh_fixes_dependency?

        audit = vulnerability_audit
        # The auditor keeps the declared ranges when the strategy doesn't allow new ones.
        audit.fix_available && (audit.top_level_ancestors.empty? || !requirements_unlocked_or_can_be?)
      end

      # Whether updating the vulnerable package itself is enough, so that the base checker finds the fix.
      sig { returns(T::Boolean) }
      def refresh_fixes_dependency?
        if @refresh_fixes_dependency.nil?
          @refresh_fixes_dependency = !dependency.top_level? && !latest_resolvable_version.nil?
        end
        @refresh_fixes_dependency
      end

      # A parent can drop a vulnerable child even when there is no newer child release.
      sig { returns(T::Boolean) }
      def numeric_version_up_to_date?
        return false unless super

        !(audit_required? && vulnerable? && vulnerability_audit.fix_available)
      end

      sig { returns(T.nilable(FileParser::BunLock)) }
      def security_lockfile
        return @security_lockfile if defined?(@security_lockfile)

        lockfile = FileParser::BunLock.root(dependency_files)
        @security_lockfile = T.let(lockfile && FileParser::BunLock.new(lockfile), T.nilable(FileParser::BunLock))
      end

      # Bun keeps a locked version that an override allows, whatever a workspace member declares.
      # A job for that member can't change the override.
      sig { returns(T::Boolean) }
      def held_by_root_override?
        lockfile = security_lockfile
        return false unless lockfile&.workspace_member?

        lockfile.overrides[dependency.name].is_a?(String)
      end

      # A direct update can still be overridden by the root manifest, so check
      # what Bun locks. A Git dependency has no version in the lockfile.
      sig { params(update: Dependency).returns(T.nilable(Dependabot::Dependency::Metadata)) }
      def expected_direct_version(update)
        locked = security_lockfile&.records&.values&.select { |record| record.name == dependency.name } || []
        { bun_direct_version: update.version } if locked.one? && T.must(locked.first).version
      end

      # Only a direct dependency that nothing else affects can be fixed by
      # changing its requirement alone. Otherwise look at every installed copy.
      sig { returns(T::Boolean) }
      def audit_required?
        return false unless security_update? && security_lockfile
        return true if !dependency.top_level? || vulnerable_copy
        return false if git_dependency?

        !T.must(security_lockfile).independent?(dependency.name)
      end

      # The parser combines the copies of a package, and can select a safe version
      # to represent them. Report the first affected copy, as the job that creates
      # the pull request does, so that SecurityAdvisory#fixed_by? can validate it.
      sig { returns(T.nilable(Dependency)) }
      def vulnerable_copy
        copy = dependency.metadata_dependencies(:all_versions)&.find do |installed|
          vulnerable_versions.include?(installed.numeric_version)
        end
        copy unless copy&.version == dependency.version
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

        return vulnerability_audit.fix_available if audit_required?

        dependency.top_level? && version_resolver.latest_version_resolvable_with_full_unlock?
      end

      sig { override.returns(T::Array[Dependabot::Dependency]) }
      def updated_dependencies_after_full_unlock
        return conflicting_updated_dependencies if audit_required?

        T.must(version_resolver.dependency_updates_from_full_unlock)
         .map { |update| build_updated_dependency(**update) }
      end

      sig { returns(T::Array[Dependabot::Dependency]) }
      def conflicting_updated_dependencies
        updated_deps = vulnerability_auditor.resolved_updates.dup
        target = vulnerable_copy || dependency

        # We don't need to directly update the target dependency if it will
        # be updated as a side effect of updating the parent. However, we need
        # to include it so it's described in the PR and we'll pass validation
        # that this dependency is at a non-vulnerable version.
        if updated_deps.none? { |dep| dep.name == target.name && dep.previous_version == target.version }
          target_version = vulnerability_audit.target_version
          updated_deps << build_updated_dependency(
            dependency: target,
            version: target_version,
            previous_version: target.version,
            removed: target_version.nil?,
            metadata: { information_only: true } # Instruct updater to not directly update this dependency
          )
        end

        # Target dependency should be first in the result to support rebases
        updated_deps.select { |dep| dep.name == dependency.name } +
          updated_deps.reject { |dep| dep.name == dependency.name }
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
            update_strategy: T.must(requirements_update_strategy)
          ).updated_requirements,
          previous_version: previous_version&.to_s,
          previous_requirements: dependency.requirements,
          package_manager: dependency.package_manager,
          subdependency_metadata: [{ production: self.dependency.production? }],
          removed: removed,
          metadata: metadata
        )
      end

      sig { returns(T.nilable(Dependabot::Version)) }
      def latest_resolvable_transitive_security_fix_version_with_no_unlock
        # Bun checks every installed copy. A newer major outside the parent's
        # range can be vulnerable even when that range contains a fix.
        return T.cast(latest_resolvable_version, T.nilable(Dependabot::Version)) if security_lockfile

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
          cooldown_options: @update_cooldown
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
            update_cooldown: @update_cooldown
          )
      end

      sig { returns(SubdependencyVersionResolver) }
      def subdependency_version_resolver
        @subdependency_version_resolver ||=
          SubdependencyVersionResolver.new(
            dependency: vulnerable_copy || dependency,
            credentials: credentials,
            dependency_files: dependency_files,
            ignored_versions: ignored_versions,
            latest_allowable_version: latest_version,
            security_advisories: security_advisories,
            repo_contents_path: repo_contents_path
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
  .register("bun", Dependabot::Bun::UpdateChecker)
