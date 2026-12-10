# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/errors"
require "dependabot/git_metadata_fetcher"
require "dependabot/github_actions/constants"
require "dependabot/github_actions/containing_branch_finder"
require "dependabot/github_actions/repository_cloner"
require "dependabot/github_actions/lockfile/reader"
require "dependabot/github_actions/requirement"
require "dependabot/github_actions/version"
require "dependabot/update_checkers"
require "dependabot/update_checkers/base"
require "dependabot/update_checkers/version_filters"

module Dependabot
  module GithubActions
    class UpdateChecker < Dependabot::UpdateCheckers::Base
      extend T::Sig

      GitSource = T.type_alias { T::Hash[Symbol, String] }

      require_relative "update_checker/finder_cache"
      require_relative "update_checker/latest_version_finder"
      require_relative "update_checker/ref_downgrade_protection"
      include RefDowngradeProtection

      sig { override.returns(T.nilable(T.any(String, Gem::Version))) }
      def latest_version
        @latest_version ||= T.let(
          T.must(latest_version_finder).latest_release_version,
          T.nilable(T.any(String, Gem::Version))
        )
      end

      sig { override.returns(T.nilable(T.any(String, Gem::Version))) }
      def latest_resolvable_version
        requirements_version = latest_resolvable_version_from_updated_requirements
        return requirements_version if requirements_version

        latest = latest_version
        current = dependency.version
        return latest unless latest && current
        return latest unless version_class.correct?(latest) && version_class.correct?(current)

        version_class.new(current) > version_class.new(latest) ? current : latest
      end

      sig { override.returns(T.nilable(T.any(String, Dependabot::Version))) }
      def latest_resolvable_version_with_no_unlock
        # No concept of "unlocking" for GitHub Actions (since no lockfile)
        dependency.version
      end

      sig { override.returns(T.nilable(Dependabot::Version)) }
      def lowest_resolvable_security_fix_version
        # Resolvability isn't an issue for GitHub Actions.
        lowest_security_fix_version
      end

      sig { override.returns(T.nilable(Dependabot::Version)) }
      def lowest_security_fix_version
        @lowest_security_fix_version ||= T.let(
          if vulnerable?
            applied_security_fix_version
          else
            T.must(latest_version_finder).lowest_security_fix_release&.version
          end,
          T.nilable(Dependabot::Version)
        )
      end

      sig { override.returns(T::Boolean) }
      def up_to_date?
        super && !relevant_requirements_changed? && !security_fix_requirements_changed?
      end

      sig { override.returns(T::Array[Dependabot::DependencyRequirement]) }
      def updated_requirements
        with_branch_repository_cache do
          dependency.requirements.map do |req|
            source = req.source_hash
            updated = updated_ref(source, onboarded: onboarded_requirement?(req))
            next req unless updated

            new_source = source_with_ref(T.must(source), updated)
            Dependabot::DependencyRequirement.create(req.merge(source: new_source))
          end
        end
      end

      private

      sig { params(requirements_to_unlock: T.nilable(Symbol)).returns(T::Boolean) }
      def numeric_version_can_update?(requirements_to_unlock:)
        return true if super
        return false unless requirements_to_unlock == :own

        relevant_requirements_changed? || security_fix_requirements_changed?
      end

      sig { returns(T::Boolean) }
      def security_fix_requirements_changed?
        return false unless vulnerable? && lowest_resolvable_security_fix_version

        dependency.requirements.zip(updated_requirements).any? do |current, updated|
          current != updated
        end
      end

      sig { returns(T::Boolean) }
      def relevant_requirements_changed?
        dependency.requirements.zip(updated_requirements).any? do |current, updated|
          next false unless updated

          current != updated && (onboarded_requirement?(current) || tag_to_sha_requirement?(current, updated))
        end
      rescue Dependabot::UpdateNotPossible
        false
      end

      sig do
        params(
          current: Dependabot::DependencyRequirement,
          updated: Dependabot::DependencyRequirement
        ).returns(T::Boolean)
      end
      def tag_to_sha_requirement?(current, updated)
        return false unless pin_to_sha?

        current_ref = current.source_string("ref")
        updated_ref = updated.source_string("ref")
        return false unless current_ref && updated_ref
        return false unless version_class.correct?(current_ref)
        return false if Dependabot::GithubActions::Version.path_based?(current_ref)

        git_commit_checker.ref_looks_like_commit_sha?(updated_ref)
      end

      # A requirement is "onboarded" when the repo carries an `actions.lock` that is
      # authoritative for the requirement's workflow. Only onboarded requirements get
      # per-source precision selection; everything else flows through the combined
      # finder exactly as before, so non-onboarded repos see byte-identical behavior.
      sig { params(req: Dependabot::DependencyRequirement).returns(T::Boolean) }
      def onboarded_requirement?(req)
        file = dependency_files.find { |f| f.name == req.file }
        return false unless file
        return false unless File.dirname(file.path.delete_prefix("/")) == WORKFLOW_DIRECTORY

        reader = lockfile_reader
        return false unless reader

        reader.onboarded?(file.path.delete_prefix("/"))
      end

      sig { returns(T.nilable(Dependabot::GithubActions::Lockfile::Reader)) }
      def lockfile_reader
        return @lockfile_reader if defined?(@lockfile_reader)

        @lockfile_reader = T.let(
          Dependabot::GithubActions::Lockfile::Reader.from_files(dependency_files),
          T.nilable(Dependabot::GithubActions::Lockfile::Reader)
        )
      end

      sig { returns(T.nilable(Dependabot::GithubActions::UpdateChecker::LatestVersionFinder)) }
      def latest_version_finder
        @latest_version_finder ||=
          T.let(
            build_latest_version_finder(dependency),
            T.nilable(Dependabot::GithubActions::UpdateChecker::LatestVersionFinder)
          )
      end

      # A finder scoped to a single requirement's source ref, so version selection
      # precision-matches THAT ref (e.g. `v4.3.1` → latest 3-segment tag) instead of
      # the combined dependency version (the lower of all refs, which flattens every
      # requirement to the coarsest precision). Finders remain scoped per ref, but share
      # one repository metadata fetcher. Falls back to the combined finder for sources
      # whose ref is not a version (SHA / branch), where precision has no meaning.
      sig { params(source: T.nilable(GitSource)).returns(LatestVersionFinder) }
      def latest_version_finder_for(source)
        ref = source&.fetch(:ref, nil)
        return T.must(latest_version_finder) unless ref && version_class.correct?(ref)

        @latest_version_finder_for ||= T.let(
          {},
          T.nilable(T::Hash[T::Array[String], LatestVersionFinder])
        )
        key = [source.fetch(:url, nil) || "", ref]
        @latest_version_finder_for[key] ||= build_latest_version_finder(per_source_dependency(source, ref))
      end

      sig { params(dep: Dependabot::Dependency).returns(LatestVersionFinder) }
      def build_latest_version_finder(dep)
        source_url = dep.requirements.filter_map { |requirement| requirement.source_string("url") }.first
        LatestVersionFinder.new(
          dependency: dep,
          credentials: credentials,
          dependency_files: dependency_files,
          security_advisories: security_advisories,
          ignored_versions: ignored_versions,
          raise_on_ignored: raise_on_ignored,
          cooldown_options: update_cooldown,
          git_metadata_fetcher: git_metadata_fetcher_for(source_url),
          branch_head_cache: T.cast(
            method(:cache_branch_heads_in_repository).to_proc,
            T.proc.params(path: String, source_url: String).void
          )
        )
      end

      sig { params(source_url: T.nilable(String)).returns(Dependabot::GitMetadataFetcher) }
      def git_metadata_fetcher_for(source_url)
        return git_metadata_fetcher unless source_url

        @source_git_metadata_fetchers ||= T.let(
          {},
          T.nilable(T::Hash[String, Dependabot::GitMetadataFetcher])
        )
        @source_git_metadata_fetchers[source_url] ||= if source_url == primary_source_url
                                                        git_metadata_fetcher
                                                      else
                                                        Dependabot::GitMetadataFetcher.new(
                                                          url: source_url,
                                                          credentials: credentials
                                                        )
                                                      end
      end

      sig { returns(T.nilable(String)) }
      def primary_source_url
        dependency.requirements.filter_map { |requirement| requirement.source_string("url") }.first
      end

      sig { returns(Dependabot::GitMetadataFetcher) }
      def git_metadata_fetcher
        @git_metadata_fetcher ||= T.let(
          Dependabot::GitMetadataFetcher.new(
            url: T.must(
              dependency.requirements.filter_map { |requirement| requirement.source_string("url") }.first
            ),
            credentials: credentials
          ),
          T.nilable(Dependabot::GitMetadataFetcher)
        )
      end

      # A synthetic single-requirement dependency whose version mirrors the precision
      # of `source[:ref]`. The downstream precision machinery keys entirely off
      # `dependency.version`, so this is what makes per-source precision selection work
      # without touching the shared combined dependency reported up to the rest of the
      # update.
      sig do
        params(source: GitSource, ref: T.nilable(String))
          .returns(Dependabot::Dependency)
      end
      def per_source_dependency(source, ref)
        Dependabot::Dependency.new(
          name: dependency.name,
          version: ref && Dependabot::GithubActions::Version.remove_leading_v(ref).to_s,
          requirements: [{ requirement: nil, groups: [], source: source, file: nil, metadata: {} }],
          package_manager: dependency.package_manager
        )
      end

      sig { returns(T::Array[Dependabot::SecurityAdvisory]) }
      def active_advisories
        security_advisories.select do |advisory|
          version = git_commit_checker.most_specific_tag_equivalent_to_pinned_ref
          version.nil? ? false : advisory.vulnerable?(version_class.new(version))
        end
      end

      sig { override.returns(T::Boolean) }
      def latest_version_resolvable_with_full_unlock?
        # Full unlock checks aren't relevant for GitHub Actions
        false
      end

      sig { override.returns(T::Array[Dependabot::Dependency]) }
      def updated_dependencies_after_full_unlock
        raise NotImplementedError
      end

      sig do
        params(
          source: T.nilable(Dependabot::DependencyRequirement::ObjectHash),
          onboarded: T::Boolean
        ).returns(T.nilable(String))
      end
      def updated_ref(source, onboarded: false)
        # TODO: Support Docker sources
        return unless git_commit_checker.git_dependency?

        git_source = git_source_for(source)
        current_ref = git_source&.fetch(:ref, nil)
        finder = onboarded ? latest_version_finder_for(git_source) : T.must(latest_version_finder)
        source_git_commit_checker = git_helper.git_commit_checker_for(git_source)

        release_ref = release_ref_for_update(source_git_commit_checker, finder, git_source)
        return release_ref if release_ref

        # Return the pinned git commit if one is available
        if source_git_commit_checker.pinned_ref_looks_like_commit_sha? &&
           (new_commit_sha = latest_commit_sha(source_git_commit_checker, finder, git_source))
          if dependency.requirements.length > 1 &&
             (new_tag = finder.latest_version_tag_for_pinned_sha_respecting_cooldown(source_git_commit_checker)) &&
             release_would_downgrade_ref?(source_git_commit_checker, git_source, new_tag)
            return current_ref
          end

          remember_selected_sha_release_version(source_git_commit_checker, finder, git_source, new_commit_sha)
          return new_commit_sha
        end

        # Otherwise we can't update the ref
        nil
      end

      sig do
        params(
          source_checker: Dependabot::GitCommitChecker,
          finder: LatestVersionFinder,
          git_source: T.nilable(GitSource)
        ).returns(T.nilable(String))
      end
      def release_ref_for_update(source_checker, finder, git_source)
        current_ref = git_source&.fetch(:ref, nil)
        if vulnerable? && (security_fix = finder.lowest_security_fix_release ||
                                         T.must(latest_version_finder).lowest_security_fix_release)
          security_fix = safe_security_fix_for_ref(source_checker, current_ref, git_source, security_fix)
          return current_ref unless security_fix

          applied_security_fixes << security_fix.version
          return ref_for_selected_release(security_fix.details, git_source: git_source, current_ref: current_ref)
        end

        return unless pinned_to_version_ref?(source_checker)

        latest_tag = finder.latest_version_tag_respecting_cooldown
        return unless latest_tag
        return current_ref if release_would_downgrade_ref?(source_checker, git_source, latest_tag)

        ref_for_selected_release(latest_tag, git_source: git_source, current_ref: current_ref)
      end

      # A SHA ending in eight date-like digits also matches the version pattern.
      sig { params(source_checker: Dependabot::GitCommitChecker).returns(T::Boolean) }
      def pinned_to_version_ref?(source_checker)
        source_checker.pinned_ref_looks_like_version? && !source_checker.pinned_ref_looks_like_commit_sha?
      end

      sig { returns(T::Boolean) }
      def pin_to_sha?
        T.cast(options.fetch(:github_actions_pin_to_sha, false), T::Boolean)
      end

      sig do
        params(
          release: Dependabot::GitTagDetails,
          current_ref: T.nilable(String)
        ).returns(String)
      end
      def ref_for_release(release, current_ref:)
        return release.tag unless pin_to_sha?
        return release.tag if current_ref && Dependabot::GithubActions::Version.path_based?(current_ref)

        T.must(release.commit_sha)
      end

      sig do
        params(source: T.nilable(Dependabot::DependencyRequirement::ObjectHash))
          .returns(T.nilable(GitSource))
      end
      def git_source_for(source)
        source && symbolize_source(source)
      end

      sig do
        params(source: Dependabot::DependencyRequirement::ObjectHash)
          .returns(GitSource)
      end
      def symbolize_source(source)
        T.cast(source.to_h { |key, value| [key.to_sym, value] }, GitSource)
      end

      sig do
        params(
          source: Dependabot::DependencyRequirement::ObjectHash,
          ref: String
        ).returns(Dependabot::DependencyRequirement::ObjectHash)
      end
      def source_with_ref(source, ref)
        updated = source.dup
        key = if source.key?(:ref)
                :ref
              elsif source.key?("ref")
                "ref"
              elsif source.keys.any?(Symbol)
                :ref
              else
                "ref"
              end
        updated[key] = ref
        updated
      end

      sig do
        params(
          source_checker: Dependabot::GitCommitChecker,
          finder: LatestVersionFinder,
          git_source: T.nilable(GitSource)
        ).returns(T.nilable(String))
      end
      def latest_commit_sha(source_checker, finder, git_source = nil)
        return unless finder.latest_version_tag
        return finder.latest_version_tag_respecting_cooldown&.commit_sha if source_checker.local_tag_for_pinned_sha

        if dependency.requirements.length > 1 && (ref = git_source&.fetch(:ref, nil))
          url = git_source.fetch(:url, nil)
          commit = finder.latest_commit_for_source(T.must(url), ref) { latest_commit_for_pinned_ref(source_checker) }
          commit ||= latest_commit_for_pinned_ref(source_checker)
          return unless commit

          return branch_commit_after_cooldown(git_source, ref, commit)
        end

        # Keep SHA rewrites aligned with the checker decision (including cooldown filtering).
        latest = finder.latest_release_version
        latest.is_a?(String) ? latest : latest_commit_for_pinned_ref(source_checker)
      end

      sig { returns(Dependabot::GitCommitChecker) }
      def git_commit_checker
        @git_commit_checker ||= T.let(git_helper.git_commit_checker, T.nilable(Dependabot::GitCommitChecker))
      end

      sig { returns(Dependabot::GithubActions::Helpers::Githelper) }
      def git_helper
        Helpers::Githelper.new(
          dependency: dependency,
          credentials: credentials,
          ignored_versions: ignored_versions,
          raise_on_ignored: raise_on_ignored,
          consider_version_branches_pinned: false,
          dependency_source_details: nil,
          git_metadata_fetcher: git_metadata_fetcher
        )
      end
    end
  end
end

Dependabot::UpdateCheckers
  .register("github_actions", Dependabot::GithubActions::UpdateChecker)
