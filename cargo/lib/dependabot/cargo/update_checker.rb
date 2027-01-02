# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/git_commit_checker"
require "dependabot/requirements_update_strategy"
require "dependabot/update_checkers"
require "dependabot/update_checkers/base"
require "dependabot/update_checkers/cooldown_calculation"

module Dependabot
  module Cargo
    class UpdateChecker < Dependabot::UpdateCheckers::Base # rubocop:disable Metrics/ClassLength
      extend T::Sig

      require_relative "update_checker/latest_version_finder"
      require_relative "update_checker/requirements_updater"
      require_relative "update_checker/version_resolver"
      require_relative "update_checker/file_preparer"

      sig { override.returns(T::Boolean) }
      def up_to_date?
        return super unless multiple_locked_versions?

        raise Dependabot::AllVersionsIgnored if only_ignored_updates_remaining?

        all_lines_current?
      end

      sig { override.params(requirements_to_unlock: T.nilable(Symbol)).returns(T::Boolean) }
      def can_update?(requirements_to_unlock:)
        return super unless multiple_locked_versions?

        results, ignored_count = locked_version_results(false) do |checker|
          checker.can_update?(requirements_to_unlock: requirements_to_unlock)
        end
        updatable = results.any?
        raise Dependabot::AllVersionsIgnored if ignored_count.positive? && !updatable

        updatable
      end

      sig do
        override.params(requirements_to_unlock: T.nilable(Symbol))
                .returns(T::Array[Dependabot::Dependency])
      end
      def updated_dependencies(requirements_to_unlock:)
        unless multiple_locked_versions?
          updates = super
          updates.each { |update| mark_verified_fallback(update, requirements_to_unlock) }
          return updates
        end

        results, ignored_count = locked_version_results([]) do |checker|
          checker.updated_dependencies(requirements_to_unlock: requirements_to_unlock)
        end
        updates = results.flatten
        raise Dependabot::AllVersionsIgnored if ignored_count.positive? && updates.empty?

        updates
      end

      sig { override.returns(T.nilable(T.any(String, Gem::Version))) }
      def latest_version
        return if path_dependency?

        raise Dependabot::AllVersionsIgnored if multiple_locked_versions? && only_ignored_updates_remaining?

        @latest_version = T.let(
          if multiple_locked_versions? && (locked_version_ignores.any? || update_cooldown)
            latest_version_across_locked_lines
          elsif git_dependency?
            latest_version_for_git_dependency
          elsif git_subdependency?
            # TODO: Dependabot can't update git sub-dependencies yet, because
            # they can't be passed to GitCommitChecker.
            nil
          else
            latest_version_finder.latest_version
          end,
          T.nilable(T.any(String, Gem::Version))
        )
      end

      sig { override.returns(T.nilable(T.any(String, Gem::Version))) }
      def latest_resolvable_version
        return if path_dependency?
        return @latest_resolvable_version if defined?(@latest_resolvable_version)

        @latest_resolvable_version = T.let(
          if git_dependency?
            latest_resolvable_version_for_git_dependency
          elsif git_subdependency?
            # TODO: Dependabot can't update git sub-dependencies yet, because
            # they can't be passed to GitCommitChecker.
            nil
          else
            fetch_latest_resolvable_version(unlock_requirement: true)
          end,
          T.nilable(T.any(String, Gem::Version))
        )
      end

      sig { override.returns(T.nilable(Gem::Version)) }
      def lowest_security_fix_version
        raise Dependabot::AllVersionsIgnored if multiple_locked_versions? && only_ignored_updates_remaining?

        latest_version_finder.lowest_security_fix_version
      end

      sig { override.returns(T.nilable(Gem::Version)) }
      def lowest_resolvable_security_fix_version
        raise "Dependency not vulnerable!" unless vulnerable?

        return @lowest_resolvable_security_fix_version if defined?(@lowest_resolvable_security_fix_version)

        result = fetch_lowest_resolvable_security_fix_version
        @lowest_resolvable_security_fix_version = T.let(
          result.is_a?(Gem::Version) ? result : nil,
          T.nilable(Gem::Version)
        )
      end

      sig { override.returns(T.nilable(T.any(String, Gem::Version))) }
      def latest_resolvable_version_with_no_unlock
        return if path_dependency?
        return @latest_resolvable_version_with_no_unlock if defined?(@latest_resolvable_version_with_no_unlock)

        @latest_resolvable_version_with_no_unlock = T.let(
          if git_dependency?
            latest_resolvable_commit_with_unchanged_git_source
          else
            fetch_latest_resolvable_version(unlock_requirement: false)
          end,
          T.nilable(T.any(String, Gem::Version))
        )
      end

      sig { override.returns(T::Array[Dependabot::DependencyRequirement]) }
      def updated_requirements
        RequirementsUpdater.new(
          requirements: dependency.requirements,
          updated_source: updated_source,
          target_version: target_version,
          update_strategy: requirements_update_strategy
        ).updated_requirements
      end

      sig { override.returns(T::Boolean) }
      def requirements_unlocked_or_can_be?
        !requirements_update_strategy.lockfile_only?
      end

      sig { returns(Dependabot::RequirementsUpdateStrategy) }
      def requirements_update_strategy
        # If passed in as an option (in the base class) honour that option
        return @requirements_update_strategy if @requirements_update_strategy

        # Cargo resolves to the newest compatible version and a bare version is a
        # caret-equivalent (compatible) requirement, so only raise the requirement
        # when it doesn't already allow the new version. Avoids needless churn and
        # MSRV bumps.
        # https://doc.rust-lang.org/cargo/reference/specifying-dependencies.html#caret-requirements
        RequirementsUpdateStrategy::BumpVersionsIfNecessary
      end

      private

      sig { override.returns(T::Boolean) }
      def latest_version_resolvable_with_full_unlock?
        # Full unlock checks aren't implemented for Rust (yet)
        false
      end

      sig { override.returns(T::Array[Dependabot::Dependency]) }
      def updated_dependencies_after_full_unlock
        raise NotImplementedError
      end

      sig { returns(T.nilable(String)) }
      def target_version
        # Unless we can resolve a new version, don't try to update to a latest
        # version (even for a library) as we rely on a resolvable version being
        # present in other areas
        return unless preferred_resolvable_version

        # No lockfile: target the latest version. With one: the resolvable version.
        no_lockfile? ? latest_version&.to_s : preferred_resolvable_version.to_s
      end

      sig { returns(T::Boolean) }
      def no_lockfile?
        dependency_files.none? { |f| f.name == "Cargo.lock" }
      end

      sig { returns(LatestVersionFinder) }
      def latest_version_finder
        @latest_version_finder = T.let(
          @latest_version_finder ||
            LatestVersionFinder.new(
              dependency: dependency,
              dependency_files: dependency_files,
              credentials: credentials,
              ignored_versions: ignored_versions,
              security_advisories: security_advisories,
              cooldown_options: update_cooldown,
              raise_on_ignored: raise_on_ignored
            ),
          T.nilable(LatestVersionFinder)
        )
        T.must(@latest_version_finder)
      end

      sig { returns(T.nilable(T.any(String, Gem::Version))) }
      def latest_version_for_git_dependency
        latest_git_version_sha
      end

      sig { returns(T.nilable(T.any(String, Gem::Version))) }
      def latest_git_version_sha
        # If the gem isn't pinned, the latest version is just the latest
        # commit for the specified branch.
        return git_commit_checker.head_commit_for_current_branch unless git_commit_checker.pinned?

        # If the dependency is pinned to a tag that looks like a version then
        # we want to update that tag. The latest version will then be the SHA
        # of the latest tag that looks like a version.
        if git_commit_checker.pinned_ref_looks_like_version?
          latest_tag = git_commit_checker.local_tag_for_latest_version(update_cooldown)
          commit_sha = latest_tag&.commit_sha
          return commit_sha || dependency.version
        end

        # If the dependency is pinned to a tag that doesn't look like a
        # version then there's nothing we can do.
        dependency.version
      end

      sig { returns(T.nilable(T.any(String, Gem::Version))) }
      def latest_resolvable_version_for_git_dependency
        # If the gem isn't pinned, the latest version is just the latest
        # commit for the specified branch.
        return latest_resolvable_commit_with_unchanged_git_source unless git_commit_checker.pinned?

        # If the dependency is pinned to a tag that looks like a version then
        # we want to update that tag. The latest version will then be the SHA
        # of the latest tag that looks like a version.
        if git_commit_checker.pinned_ref_looks_like_version? &&
           latest_git_tag_is_resolvable?
          new_tag = git_commit_checker.local_tag_for_latest_version(update_cooldown)
          return T.must(T.must(new_tag).commit_sha)
        end

        # If the dependency is pinned then there's nothing we can do.
        dependency.version
      end

      sig { returns(T::Boolean) }
      def latest_git_tag_is_resolvable?
        unless defined?(@latest_git_tag_is_resolvable_checked)
          @latest_git_tag_is_resolvable_checked = T.let(
            nil,
            T.nilable(T::Boolean)
          )
        end
        @git_tag_resolvable = T.let(nil, T.nilable(T::Boolean)) unless defined?(@git_tag_resolvable)

        return T.must(@git_tag_resolvable) if @latest_git_tag_is_resolvable_checked

        @latest_git_tag_is_resolvable_checked = true

        return false if git_commit_checker.local_tag_for_latest_version(update_cooldown).nil?

        replacement_tag = T.must(git_commit_checker.local_tag_for_latest_version(update_cooldown))

        prepared_files = FilePreparer.new(
          dependency_files: dependency_files,
          dependency: dependency,
          unlock_requirement: true,
          replacement_git_pin: replacement_tag.tag
        ).prepared_dependency_files

        VersionResolver.new(
          dependency: dependency,
          prepared_dependency_files: prepared_files,
          original_dependency_files: dependency_files,
          credentials: credentials
        ).latest_resolvable_version
        @git_tag_resolvable = true
      rescue SharedHelpers::HelperSubprocessFailed => e
        raise e unless e.message.include?("versions conflict")

        @git_tag_resolvable = false
      end

      sig { returns(T.nilable(T.any(String, Gem::Version))) }
      def latest_resolvable_commit_with_unchanged_git_source
        fetch_latest_resolvable_version(unlock_requirement: false)
      rescue SharedHelpers::HelperSubprocessFailed => e
        # Resolution may fail, as Cargo updates straight to the tip of the
        # branch. Just return `nil` if it does (so no update).
        return if e.message.include?("versions conflict")

        raise e
      end

      sig { params(unlock_requirement: T::Boolean).returns(T.nilable(T.any(String, Gem::Version))) }
      def resolve_version(unlock_requirement:)
        # Raising AllVersionsIgnored bypasses the caller's version cache,
        # so cache ignored resolutions separately to avoid rerunning Cargo.
        raise Dependabot::AllVersionsIgnored if @ignored_unlock_modes&.include?(unlock_requirement)

        resolver = version_resolver(unlock_requirement: unlock_requirement)
        selected_version = resolver.latest_resolvable_version
        return selected_version unless selected_version.is_a?(Gem::Version)

        locked_version = current_version
        return selected_version unless locked_version && selected_version > locked_version

        resolve_transitive_policy(selected_version, resolver: resolver, unlock_requirement: unlock_requirement)
      end

      # Cargo's `name:version` target is ambiguous only if multiple locked packages match it.
      sig { params(locked_source: T.nilable(String)).returns(T::Boolean) }
      def targets_single_locked_version?(locked_source)
        return true unless dependency.metadata.key?(:all_versions)
        return false unless locked_source

        matching_versions = locked_version_dependencies.select { |line| line.version == dependency.version }
        return false unless matching_versions.one?

        T.must(matching_versions.first).metadata[:cargo_package_source] == locked_source
      end

      # Without a registry fallback path, preserve the existing behavior: only a per-version ignore rule
      # can block Cargo's selection.
      sig do
        params(
          selected_version: Gem::Version, resolver: VersionResolver, unlock_requirement: T::Boolean
        ).returns(T.nilable(Gem::Version))
      end
      def resolve_transitive_policy(selected_version, resolver:, unlock_requirement:)
        selected_version_ignored = ignored_version?(selected_version)
        return selected_version unless selected_version_ignored || update_cooldown

        locked_source = transitive_fallback_source(resolver)
        return selected_version unless targets_single_locked_version?(locked_source)

        if locked_source
          return resolve_registry_selection(
            selected_version,
            resolver: resolver,
            locked_source: locked_source,
            selected_version_ignored: selected_version_ignored,
            unlock_requirement: unlock_requirement
          )
        end

        return selected_version unless selected_version_ignored && locked_version_ignores.key?(dependency.version)

        ignored_resolution(unlock_requirement)
      end

      sig { params(resolver: VersionResolver).returns(T.nilable(String)) }
      def transitive_fallback_source(resolver)
        # Vulnerable dependencies use the existing lowest-security-fix path.
        return if dependency.top_level? || vulnerable?

        resolver.locked_registry_source
      end

      # Keep a permitted registry selection or try a fallback. If neither is available, do not propose an update.
      sig do
        params(
          selected_version: Gem::Version,
          resolver: VersionResolver,
          locked_source: String,
          selected_version_ignored: T::Boolean,
          unlock_requirement: T::Boolean
        ).returns(T.nilable(Gem::Version))
      end
      def resolve_registry_selection(
        selected_version,
        resolver:,
        locked_source:,
        selected_version_ignored:,
        unlock_requirement:
      )
        selected_version_excluded = selected_version_ignored || latest_version_finder.cooling_down?(
          locked_source: locked_source, selected_version: selected_version
        )
        return selected_version unless selected_version_excluded

        fallback_version = verify_transitive_fallback(resolver, locked_source, selected_version, unlock_requirement)
        return fallback_version if fallback_version
        return ignored_resolution(unlock_requirement) if selected_version_ignored

        current_version
      end

      # Keep the locked version unless ignored updates should raise. In that case, cache the ignored outcome
      # for this unlock mode and raise AllVersionsIgnored.
      sig { params(unlock_requirement: T::Boolean).returns(T.nilable(Gem::Version)) }
      def ignored_resolution(unlock_requirement)
        return current_version unless raise_on_ignored

        @ignored_unlock_modes ||= T.let(Set.new, T.nilable(T::Set[T::Boolean]))
        @ignored_unlock_modes.add(unlock_requirement)
        raise Dependabot::AllVersionsIgnored
      end

      # Try permitted candidates newest first. Record the first verified version and source for this unlock mode
      # so the emitted update can require the same lockfile transition.
      sig do
        params(
          resolver: VersionResolver,
          locked_source: String,
          excluded_version: Gem::Version,
          unlock_requirement: T::Boolean
        ).returns(T.nilable(Dependabot::Version))
      end
      def verify_transitive_fallback(resolver, locked_source, excluded_version, unlock_requirement)
        candidates = latest_version_finder.fallback_candidates(
          locked_source: locked_source, excluded_version: excluded_version
        )
        fallback_version = candidates.find { |candidate| resolver.precise_update_applies?(candidate: candidate) }
        return unless fallback_version

        @verified_fallbacks ||= T.let({}, T.nilable(T::Hash[T::Boolean, [String, String]]))
        @verified_fallbacks[unlock_requirement] = [fallback_version.to_s, locked_source]
        fallback_version
      end

      # Only the emitted update carries the precise target marker, so probing another unlock mode
      # or checking another locked line cannot pin an unrelated version.
      sig { params(update: Dependency, requirements_to_unlock: T.nilable(Symbol)).void }
      def mark_verified_fallback(update, requirements_to_unlock)
        unlock_requirement = requirements_to_unlock == :own
        fallback = @verified_fallbacks&.[](unlock_requirement)
        return unless fallback

        version, source = fallback
        return unless update.version == version

        update.metadata[:cargo_precise_fallback] = true
        update.metadata[:cargo_package_source] = source
      end

      sig { params(unlock_requirement: T::Boolean).returns(VersionResolver) }
      def version_resolver(unlock_requirement:)
        prepared_files = FilePreparer.new(
          dependency_files: dependency_files,
          dependency: dependency,
          unlock_requirement: unlock_requirement,
          latest_allowable_version: latest_version
        ).prepared_dependency_files

        VersionResolver.new(
          dependency: dependency,
          prepared_dependency_files: prepared_files,
          original_dependency_files: dependency_files,
          credentials: credentials
        )
      end

      sig { params(unlock_requirement: T::Boolean).returns(T.nilable(T.any(String, Gem::Version))) }
      def fetch_latest_resolvable_version(unlock_requirement:)
        result = resolve_version(unlock_requirement: unlock_requirement)

        # If the resolver returns a version higher than latest_version, cap it at latest_version
        # This handles cases where the resolver might pick prereleases or incorrect versions
        # Only apply this logic for semantic versions, not git SHAs
        if result && latest_version &&
           !git_dependency? &&
           version_class.correct?(result.to_s) &&
           version_class.correct?(latest_version.to_s) &&
           version_class.new(result.to_s) > version_class.new(latest_version.to_s)
          latest_version
        else
          result
        end
      end

      sig { returns(T.nilable(T.any(String, Gem::Version))) }
      def fetch_lowest_resolvable_security_fix_version
        fix_version = lowest_security_fix_version
        return latest_resolvable_version if fix_version.nil?

        return latest_resolvable_version if path_dependency? || git_dependency? || git_subdependency?

        prepared_files = FilePreparer.new(
          dependency_files: dependency_files,
          dependency: dependency,
          unlock_requirement: true,
          latest_allowable_version: fix_version
        ).prepared_dependency_files

        resolved_fix_version = VersionResolver.new(
          dependency: dependency,
          prepared_dependency_files: prepared_files,
          original_dependency_files: dependency_files,
          credentials: credentials
        ).latest_resolvable_version

        return fix_version if fix_version == resolved_fix_version

        latest_resolvable_version
      end

      sig { returns(T.nilable(Dependabot::DependencyRequirement::ObjectHash)) }
      def updated_source
        # Never need to update source, unless a git_dependency
        return dependency_source_details unless git_dependency?

        # Update the git tag if updating a pinned version
        if git_commit_checker.pinned_ref_looks_like_version? &&
           latest_git_tag_is_resolvable?
          new_tag = T.must(git_commit_checker.local_tag_for_latest_version(update_cooldown))
          return source_with_ref(T.must(dependency_source_details), new_tag.tag)
        end

        # Otherwise return the original source
        dependency_source_details
      end

      sig { returns(T.nilable(Dependabot::DependencyRequirement::ObjectHash)) }
      def dependency_source_details
        dependency.source_details
      end

      sig do
        params(
          source: Dependabot::DependencyRequirement::ObjectHash,
          ref: String
        ).returns(Dependabot::DependencyRequirement::ObjectHash)
      end
      def source_with_ref(source, ref)
        updated_source = source.dup
        key = if source.key?(:ref)
                :ref
              elsif source.key?("ref")
                "ref"
              elsif source.keys.any?(Symbol)
                :ref
              else
                "ref"
              end
        updated_source[key] = ref
        updated_source
      end

      sig { returns(T::Boolean) }
      def git_dependency?
        git_commit_checker.git_dependency?
      end

      sig { returns(T::Boolean) }
      def git_subdependency?
        return false if dependency.top_level?

        !version_class.correct?(dependency.version)
      end

      sig { returns(T::Boolean) }
      def path_dependency?
        dependency.source_type == "path"
      end

      sig { returns(T::Boolean) }
      def multiple_locked_versions?
        sources = locked_version_dependencies.map { |candidate| candidate.metadata[:cargo_package_source] }.uniq
        !dependency.top_level? && locked_version_dependencies.length > 1 && sources.one?
      end

      sig { returns(T::Array[Dependabot::Dependency]) }
      def locked_version_dependencies
        @locked_version_dependencies ||= T.let(
          begin
            all_versions = dependency.metadata[:all_versions]
            candidates = all_versions.is_a?(Array) ? all_versions.grep(Dependabot::Dependency) : []
            numeric_candidates = candidates.select do |candidate|
              !candidate.top_level? && version_class.correct?(candidate.version)
            end
            numeric_candidates.uniq { |candidate| [candidate.version, candidate.metadata[:cargo_package_source]] }
          end,
          T.nilable(T::Array[Dependabot::Dependency])
        )
      end

      sig { returns(T::Array[Dependabot::Cargo::UpdateChecker]) }
      def locked_version_checkers
        @locked_version_checkers ||= T.let(
          locked_version_dependencies_to_check.map do |locked_dependency|
            self.class.new(
              dependency: locked_dependency,
              dependency_files: dependency_files,
              repo_contents_path: repo_contents_path,
              credentials: credentials,
              ignored_versions: locked_version_ignores.fetch(locked_dependency.version, ignored_versions),
              security_advisories: security_advisories,
              raise_on_ignored: raise_on_ignored,
              requirements_update_strategy: requirements_update_strategy,
              dependency_group: dependency_group,
              update_cooldown: update_cooldown,
              options: options
            )
          end,
          T.nilable(T::Array[Dependabot::Cargo::UpdateChecker])
        )
      end

      # The updater supplies per-version ignore ranges only when they differ
      # between locked versions. Otherwise, all versions share ignored_versions.
      sig { returns(T::Hash[T.nilable(String), T::Array[String]]) }
      def locked_version_ignores
        T.cast(
          options.fetch(:cargo_ignored_versions_by_locked_version, {}),
          T::Hash[T.nilable(String), T::Array[String]]
        )
      end

      sig { params(version: Gem::Version).returns(T::Boolean) }
      def ignored_version?(version)
        ignore_requirements.any? { |requirement| requirement.satisfied_by?(version) }
      end

      # Ignore ranges are relative to each locked version, so the lowest
      # version's ranges may exclude valid updates to newer locked versions.
      sig { returns(T.nilable(Gem::Version)) }
      def latest_version_across_locked_lines
        versions, = locked_version_results(nil, &:latest_version)
        propagate_locked_version_cooldown
        versions.grep(Gem::Version).max
      end

      # The updater inspects the aggregate dependency for cooldown warnings,
      # but release dates are checked on each locked version independently.
      sig { void }
      def propagate_locked_version_cooldown
        key = Dependabot::UpdateCheckers::CooldownCalculation::DATE_UNAVAILABLE_METADATA_KEY
        missing_date = locked_version_checkers.any? do |checker|
          Dependabot::UpdateCheckers::CooldownCalculation.cooldown_date_unavailable?(checker.dependency)
        end

        if missing_date
          dependency.metadata[key] = true
        else
          dependency.metadata.delete(key)
        end
      end

      # The operations layer only rescues AllVersionsIgnored around its
      # preflight probes (latest_version, and lowest_security_fix_version for
      # security jobs); anywhere else the error halts the whole update run.
      # These helpers let those probes raise when ignored lines leave nothing
      # actionable, so a mixed ignored/at-ceiling dependency surfaces as a
      # clean ignored skip, and the aggregate overrides below can never be
      # the first place the error appears.
      sig { returns(T::Boolean) }
      def only_ignored_updates_remaining?
        evaluate_locked_line_currency
        T.must(@only_ignored_updates_remaining)
      end

      sig { returns(T::Boolean) }
      def all_lines_current?
        evaluate_locked_line_currency
        T.must(@all_lines_current)
      end

      sig { void }
      def evaluate_locked_line_currency
        return if defined?(@all_lines_current)

        results, ignored_count = locked_version_results(true) do |checker|
          next true if checker.up_to_date?

          # Preflight the same unlock mode the updater will use so it can reuse Cargo's candidate probes.
          resolved_version = if checker.requirements_unlocked_or_can_be?
                               checker.latest_resolvable_version
                             else
                               checker.latest_resolvable_version_with_no_unlock
                             end
          resolved_version&.to_s == checker.dependency.version
        end
        @all_lines_current = T.let(results.all?, T.nilable(T::Boolean))
        @only_ignored_updates_remaining = T.let(ignored_count.positive? && results.all?, T.nilable(T::Boolean))
      end

      # Evaluates the block for every locked-line checker, substituting
      # ignored_result for lines whose updates are all ignored. Returns the
      # results alongside the ignored-line count so callers can re-raise
      # AllVersionsIgnored when ignored lines exist and no other line yields
      # an actionable result.
      sig do
        type_parameters(:U)
          .params(
            ignored_result: T.type_parameter(:U),
            _blk: T.proc.params(checker: Dependabot::Cargo::UpdateChecker).returns(T.type_parameter(:U))
          ).returns([T::Array[T.type_parameter(:U)], Integer])
      end
      def locked_version_results(ignored_result, &_blk)
        ignored_count = 0
        results = locked_version_checkers.map do |checker|
          yield(checker)
        rescue Dependabot::AllVersionsIgnored
          ignored_count += 1
          ignored_result
        end

        [results, ignored_count]
      end

      sig { returns(T::Array[Dependabot::Dependency]) }
      def locked_version_dependencies_to_check
        return locked_version_dependencies if security_advisories.empty?

        locked_version_dependencies.select do |candidate|
          version = version_class.new(T.must(candidate.version))
          security_advisories.any? { |advisory| advisory.vulnerable?(version) }
        end
      end

      sig { returns(GitCommitChecker) }
      def git_commit_checker
        @git_commit_checker = T.let(
          @git_commit_checker ||
            GitCommitChecker.new(
              dependency: dependency,
              credentials: credentials
            ),
          T.nilable(GitCommitChecker)
        )
        T.must(@git_commit_checker)
      end
    end
  end
end

Dependabot::UpdateCheckers.register("cargo", Dependabot::Cargo::UpdateChecker)
