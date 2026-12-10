# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/update_checkers/base"

# The update checker includes this module in its class body, so requiring the checker
# here would be circular. Declaring the same superclass lets either file load first.
module Dependabot
  module GithubActions
    class UpdateChecker < Dependabot::UpdateCheckers::Base
      module RefDowngradeProtection
        extend T::Helpers
        extend T::Sig

        requires_ancestor { Dependabot::GithubActions::UpdateChecker }

        private

        sig do
          params(requirements: T::Array[T.any(Dependabot::DependencyRequirement, Dependabot::Version)])
            .returns(T.nilable(Dependabot::Version))
        end
        def combined_version_for_requirements(requirements)
          requirements.filter_map { |requirement| version_for_requirement(requirement) }.min
        end

        sig { returns(T.nilable(T.any(String, Dependabot::Version))) }
        def latest_resolvable_version_from_updated_requirements
          return if vulnerable?

          requirements_version = combined_version_for_requirements(updated_requirements)
          return unless requirements_version

          current = dependency.version
          return requirements_version unless current && version_class.correct?(current)

          version_class.new(current) > requirements_version ? current : requirements_version
        end

        sig do
          params(requirement: T.any(Dependabot::DependencyRequirement, Dependabot::Version))
            .returns(T.nilable(Dependabot::Version))
        end
        def version_for_requirement(requirement)
          return requirement if requirement.is_a?(Dependabot::Version)

          ref = requirement.source_string("ref")
          return unless ref

          source = git_source_for(requirement.source_hash)
          return unless source

          selected_version = selected_release_version(source, ref)
          return selected_version if selected_version

          source_checker = git_helper.git_commit_checker_for(source)
          if source_checker.pinned_ref_looks_like_commit_sha?
            tag = source_checker.local_tag_for_pinned_sha
            return parsed_version_for_ref(tag) if tag

            return
          end

          parsed_version_for_ref(ref)
        end

        # A ref that would be downgraded by the dependency-wide fix moves to its own
        # newer fix, so report the combined version of all resulting requirements.
        sig { returns(T.nilable(Dependabot::Version)) }
        def applied_security_fix_version
          return unless vulnerable? && T.must(latest_version_finder).lowest_security_fix_release

          applied_security_fixes.clear
          combined_resolved_version_for_requirements(updated_requirements + applied_security_fixes)
        rescue Dependabot::UpdateNotPossible
          nil
        end

        sig do
          params(requirements: T::Array[T.any(Dependabot::DependencyRequirement, Dependabot::Version)])
            .returns(T.nilable(Dependabot::Version))
        end
        def combined_resolved_version_for_requirements(requirements)
          requirements.filter_map do |requirement|
            next requirement if requirement.is_a?(Dependabot::Version)

            source = git_source_for(requirement.source_hash)
            ref = source&.fetch(:ref, nil)
            next unless source && ref

            selected = selected_release_version(source, ref)
            next selected if selected

            source_checker = git_helper.git_commit_checker_for(source)
            resolved_version = current_version_for_downgrade(
              source_checker,
              ref,
              source_url: source.fetch(:url, nil)
            )
            version_class.new(resolved_version) if resolved_version
          end.min
        end

        sig { returns(T::Array[Dependabot::Version]) }
        def applied_security_fixes
          @applied_security_fixes ||= T.let([], T.nilable(T::Array[Dependabot::Version]))
        end

        sig do
          params(
            git_source: T.nilable(Dependabot::GithubActions::UpdateChecker::GitSource),
            ref: String,
            version: T.nilable(Dependabot::Version)
          ).void
        end
        def remember_selected_release_version(git_source, ref, version)
          url = git_source&.fetch(:url, nil)
          return unless url && version && ref.match?(/\A[0-9a-f]{40}\z/i)

          @selected_release_versions ||= T.let(
            {},
            T.nilable(T::Hash[T::Array[String], Dependabot::Version])
          )
          @selected_release_versions[[url, ref]] = version
        end

        sig do
          params(
            release: Dependabot::GitTagDetails,
            git_source: T.nilable(Dependabot::GithubActions::UpdateChecker::GitSource),
            current_ref: T.nilable(String)
          ).returns(String)
        end
        def ref_for_selected_release(release, git_source:, current_ref:)
          updated_ref = ref_for_release(release, current_ref: current_ref)
          remember_selected_release_version(git_source, updated_ref, release_version_for_downgrade(release))
          updated_ref
        end

        sig do
          params(
            source_checker: Dependabot::GitCommitChecker,
            finder: Dependabot::GithubActions::UpdateChecker::LatestVersionFinder,
            git_source: T.nilable(Dependabot::GithubActions::UpdateChecker::GitSource),
            commit_sha: String
          ).void
        end
        def remember_selected_sha_release_version(source_checker, finder, git_source, commit_sha)
          return unless source_checker.pinned_ref_looks_like_commit_sha?

          release = finder.latest_version_tag_respecting_cooldown
          return unless release && release.commit_sha == commit_sha

          remember_selected_release_version(
            git_source,
            commit_sha,
            release_version_for_downgrade(release)
          )
        end

        sig { params(source: GitSource, ref: String, commit: String).returns(String) }
        def branch_commit_after_cooldown(source, ref, commit)
          @branch_commit_cooldowns ||= T.let({}, T.nilable(T::Hash[T::Array[T.nilable(String)], T::Boolean]))
          key = [source.fetch(:url, nil), commit]
          in_cooldown = @branch_commit_cooldowns.fetch(key) do
            finder = build_latest_version_finder(per_source_dependency(source, nil))
            @branch_commit_cooldowns[key] = finder.branch_commit_in_cooldown?(commit)
          end
          in_cooldown ? ref : commit
        end

        sig do
          params(git_source: GitSource, ref: String)
            .returns(T.nilable(Dependabot::Version))
        end
        def selected_release_version(git_source, ref)
          return unless ref.match?(/\A[0-9a-f]{40}\z/i)

          url = git_source.fetch(:url, nil)
          return unless url

          @selected_release_versions ||= T.let(
            {},
            T.nilable(T::Hash[T::Array[String], Dependabot::Version])
          )
          @selected_release_versions[[url, ref]]
        end

        sig do
          params(
            source_checker: Dependabot::GitCommitChecker,
            current_ref: T.nilable(String),
            release: Dependabot::GitTagDetails,
            source_url: T.nilable(String)
          ).returns(T::Boolean)
        end
        def release_downgrades_ref?(source_checker, current_ref, release, source_url: nil)
          return false unless current_ref && release.version

          target_version = release_version_for_downgrade(release)
          current_version = current_version_for_downgrade(source_checker, current_ref, source_url: source_url)
          return false unless current_version && version_class.correct?(current_version)

          version_class.new(current_version) > target_version
        end

        sig do
          params(
            source_checker: Dependabot::GitCommitChecker,
            git_source: T.nilable(Dependabot::GithubActions::UpdateChecker::GitSource),
            release: Dependabot::GitTagDetails
          ).returns(T::Boolean)
        end
        def release_would_downgrade_ref?(source_checker, git_source, release)
          release_downgrades_ref?(
            source_checker,
            git_source&.fetch(:ref, nil),
            release,
            source_url: git_source&.fetch(:url, nil)
          )
        end

        sig { params(release: Dependabot::GitTagDetails).returns(Dependabot::Version) }
        def release_version_for_downgrade(release)
          version = version_class.new(T.must(release.version).to_s)
          return version if full_version_ref?(version.to_s)
          return version unless release.commit_sha

          tagged_line_version(release.tag, release.commit_sha, version) || version
        end

        sig do
          params(
            source_checker: Dependabot::GitCommitChecker,
            current_ref: String,
            source_url: T.nilable(String)
          ).returns(T.nilable(String))
        end
        def current_version_for_downgrade(source_checker, current_ref, source_url: nil)
          cache_key = [source_url, current_ref]
          @current_version_for_downgrade ||= T.let(
            {},
            T.nilable(T::Hash[T::Array[T.nilable(String)], T.nilable(String)])
          )
          cache = @current_version_for_downgrade
          return cache.fetch(cache_key) if cache.key?(cache_key)

          cache[cache_key] = resolve_current_version_for_downgrade(source_checker, current_ref)
        end

        sig { params(source_checker: Dependabot::GitCommitChecker, current_ref: String).returns(T.nilable(String)) }
        def resolve_current_version_for_downgrade(source_checker, current_ref)
          if source_checker.pinned_ref_looks_like_commit_sha?
            tag = source_checker.local_tag_for_pinned_sha
            return tag && parsed_version_for_ref(tag)&.to_s
          end

          version = parsed_version_for_ref(current_ref)
          return unless version
          return version.to_s if full_version_ref?(version.to_s)

          current_line_version(source_checker, current_ref, version)
        end

        sig do
          params(
            source_checker: Dependabot::GitCommitChecker,
            current_ref: String,
            version: Dependabot::Version
          ).returns(String)
        end
        def current_line_version(source_checker, current_ref, version)
          commit_sha = source_checker.head_commit_for_local_branch(current_ref)
          (tagged_line_version(current_ref, commit_sha, version) || version).to_s
        end

        # The highest more precise tag that shares a floating ref's commit, prefix and
        # release line, e.g. v1.4.2 or v1.4 for a `v1` tag on the same commit.
        sig do
          params(
            ref_name: String,
            commit_sha: T.nilable(String),
            version: Dependabot::Version
          ).returns(T.nilable(Dependabot::Version))
        end
        def tagged_line_version(ref_name, commit_sha, version)
          prefix = version_ref_prefix(ref_name)
          git_metadata_fetcher.refs_for_upload_pack.filter_map do |ref|
            next unless ref.ref_type == Dependabot::RefType::Tag && version_ref_prefix(ref.name) == prefix

            line_tag_version(ref, commit_sha, version)
          end.max
        end

        sig do
          params(
            ref: Dependabot::GitRef,
            commit_sha: T.nilable(String),
            version: Dependabot::Version
          ).returns(T.nilable(Dependabot::Version))
        end
        def line_tag_version(ref, commit_sha, version)
          return unless ref.commit_sha == commit_sha

          tag_version = parsed_version_for_ref(ref.name)
          return unless tag_version

          release_segments = version.release.segments
          tag_segments = tag_version.release.segments
          return unless tag_segments.length > release_segments.length
          return unless tag_segments.first(release_segments.length) == release_segments

          tag_version
        end

        # The part of a version ref before its version, ignoring a trailing `v` so that
        # `v1` and `1.0.0` share a prefix while `tool/v1.9.0` does not.
        sig { params(ref: String).returns(String) }
        def version_ref_prefix(ref)
          version = ref.match(Dependabot::GitCommitChecker::VERSION_REGEX)&.named_captures&.fetch("version", nil)
          return ref.delete_suffix(version).sub(/v\z/i, "") if version
          return "" unless version_class.correct?(ref)

          ref.delete_suffix(Dependabot::GithubActions::Version.remove_leading_v(ref).to_s).sub(/v\z/i, "")
        end

        sig { params(ref: String).returns(T::Boolean) }
        def full_version_ref?(ref)
          version = parsed_version_for_ref(ref)
          !!(version && version.release.segments.length >= 3)
        end

        sig { params(ref: String).returns(T.nilable(Dependabot::Version)) }
        def parsed_version_for_ref(ref)
          version = ref.match(Dependabot::GitCommitChecker::VERSION_REGEX)&.named_captures&.fetch("version", nil)
          if Dependabot::GithubActions::Version.path_based?(ref)
            version ||= Dependabot::GithubActions::Version.remove_leading_v(ref)
          elsif version_class.correct?(ref)
            version ||= ref
          end
          return unless version && version_class.correct?(version)

          version_class.new(version)
        end

        # The lowest non-vulnerable release above this source's own version, so a ref
        # on a newer release line isn't moved back to the dependency-wide fix. A floating
        # ref is searched at its own precision first, then from the release it points at.
        sig do
          params(
            source_checker: Dependabot::GitCommitChecker,
            git_source: T.nilable(Dependabot::GithubActions::UpdateChecker::GitSource)
          ).returns(T.nilable(Dependabot::GithubActions::Package::ReleaseCandidate))
        end
        def ref_security_fix_release(source_checker, git_source)
          current_ref = git_source&.fetch(:ref, nil)
          return unless git_source && current_ref

          current_version = current_version_for_downgrade(
            source_checker,
            current_ref,
            source_url: git_source.fetch(:url, nil)
          )
          return unless current_version

          ref_version = version_class.correct?(current_ref) ? current_ref : current_version
          source_url = git_source.fetch(:url, nil)
          [ref_version, current_version].uniq.each do |floor|
            fixes = build_latest_version_finder(per_source_dependency(git_source, floor))
                    .lowest_security_fix_releases
            fix = fixes.find do |candidate|
              release_fixes_ref?(source_checker, current_ref, candidate.details, source_url: source_url)
            end
            return fix if fix
          end
          nil
        end

        sig do
          params(
            source_checker: Dependabot::GitCommitChecker,
            current_ref: T.nilable(String),
            git_source: T.nilable(Dependabot::GithubActions::UpdateChecker::GitSource),
            security_fix: Dependabot::GithubActions::Package::ReleaseCandidate
          ).returns(T.nilable(Dependabot::GithubActions::Package::ReleaseCandidate))
        end
        def safe_security_fix_for_ref(source_checker, current_ref, git_source, security_fix)
          return security_fix unless current_ref

          source_url = git_source&.fetch(:url, nil)
          return security_fix if release_fixes_ref?(
            source_checker,
            current_ref,
            security_fix.details,
            source_url: source_url
          )
          return unless source_ref_vulnerable?(source_checker, current_ref, source_url: source_url)

          ref_security_fix_release(source_checker, git_source) ||
            raise(Dependabot::UpdateNotPossible, [dependency.name])
        end

        # A floating tag is checked against the release it points at, since its own
        # version (e.g. `3`) can fall outside a range that release is in.
        sig do
          params(
            source_checker: Dependabot::GitCommitChecker,
            current_ref: String,
            release: Dependabot::GitTagDetails,
            source_url: T.nilable(String)
          ).returns(T::Boolean)
        end
        def release_fixes_ref?(source_checker, current_ref, release, source_url: nil)
          return false if release_downgrades_ref?(source_checker, current_ref, release, source_url: source_url)

          version = release_version_for_downgrade(release)
          security_advisories.none? { |advisory| advisory.vulnerable?(version) }
        end

        sig do
          params(
            source_checker: Dependabot::GitCommitChecker,
            current_ref: T.nilable(String),
            source_url: T.nilable(String)
          ).returns(T::Boolean)
        end
        def source_ref_vulnerable?(source_checker, current_ref, source_url: nil)
          return true unless current_ref

          current_version = current_version_for_downgrade(source_checker, current_ref, source_url: source_url)
          return true unless current_version && version_class.correct?(current_version)

          security_advisories.any? do |advisory|
            advisory.vulnerable?(version_class.new(current_version))
          end
        end
      end
    end
  end
end
