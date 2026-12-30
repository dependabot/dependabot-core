# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/dependency_requirement"
require "dependabot/update_checkers"
require "dependabot/update_checkers/base"
require "dependabot/update_checkers/version_filters"
require "dependabot/git_commit_checker"
require "dependabot/swift/native_requirement"
require "dependabot/swift/file_updater/manifest_updater"
require "dependabot/swift/xcode_file_helpers"

module Dependabot
  module Swift
    class UpdateChecker < Dependabot::UpdateCheckers::Base
      extend T::Sig

      IGNORE_RANGE_PATTERN = /\A\s*(?<operator>>=|>|<=|<)\s*(?<version>\S+)\s*\z/
      IGNORE_NUMERIC_VERSION_PATTERN = /\A\d+(?:\.\d+)?(?:\.0)?\z/
      LEGACY_PRERELEASE_SENTINEL_PATTERN = /\A\d+(?:\.\d+)?\.a\z/

      require_relative "update_checker/requirements_updater"
      require_relative "update_checker/version_resolver"
      require_relative "update_checker/xcode_version_resolver"

      sig { override.returns(T.nilable(Dependabot::Version)) }
      def latest_version
        @latest_version ||= T.let(fetch_latest_version, T.nilable(Dependabot::Version))
      end

      sig { override.returns(T.nilable(Dependabot::Version)) }
      def latest_resolvable_version
        @latest_resolvable_version = T.let(fetch_latest_resolvable_version, T.nilable(Dependabot::Version))
      end

      sig { override.returns(T.noreturn) }
      def latest_resolvable_version_with_no_unlock
        raise NotImplementedError
      end

      sig { override.returns(T.nilable(Dependabot::Version)) }
      def lowest_security_fix_version
        @lowest_security_fix_version ||= T.let(fetch_lowest_security_fix_version, T.nilable(Dependabot::Version))
      end

      sig { override.returns(T.nilable(Dependabot::Version)) }
      def lowest_resolvable_security_fix_version
        raise "Dependency not vulnerable!" unless vulnerable?

        @lowest_resolvable_security_fix_version = T.let(
          fetch_lowest_resolvable_security_fix_version,
          T.nilable(Dependabot::Version)
        )
      end

      sig { override.returns(T::Array[Dependabot::DependencyRequirement]) }
      def updated_requirements
        return updated_xcode_requirements if xcode_spm_mode?

        # If no target version is available, return old requirements unchanged
        target = preferred_resolvable_version
        return old_requirements unless target

        RequirementsUpdater.new(
          requirements: old_requirements,
          target_version: target
        ).updated_requirements
      end

      sig { override.returns(T::Array[String]) }
      def ignored_versions
        super.map { |requirement| normalize_legacy_ignore_range(requirement) }
      end

      private

      sig { params(requirement_string: String).returns(String) }
      def normalize_legacy_ignore_range(requirement_string)
        requirements = requirement_string.split(",").map(&:strip)
        return requirement_string unless requirements.any? { |requirement| legacy_prerelease_sentinel?(requirement) }

        requirements.map { |requirement| normalize_legacy_ignore_requirement(requirement) }.join(", ")
      end

      sig { params(requirement: String).returns(T::Boolean) }
      def legacy_prerelease_sentinel?(requirement)
        match = IGNORE_RANGE_PATTERN.match(requirement)
        return false unless match

        match[:operator] == ">=" &&
          LEGACY_PRERELEASE_SENTINEL_PATTERN.match?(T.must(match[:version]))
      end

      sig { params(requirement: String).returns(String) }
      def normalize_legacy_ignore_requirement(requirement)
        match = IGNORE_RANGE_PATTERN.match(requirement)
        return requirement unless match

        operator = T.must(match[:operator])
        version = T.must(match[:version])
        sentinel = operator == ">=" && LEGACY_PRERELEASE_SENTINEL_PATTERN.match?(version)
        exclusive_upper = operator == "<" && IGNORE_NUMERIC_VERSION_PATTERN.match?(version)
        return requirement unless sentinel || exclusive_upper

        release = version.delete_suffix(".a").split(".")
        release << "0" while release.length < 3
        "#{operator} #{release.join('.')}-0"
      end

      sig { returns(T::Array[Dependabot::DependencyRequirement]) }
      def updated_xcode_requirements
        # If no target version is available (e.g., revision-only or branch-pinned
        # dependency), return old requirements unchanged
        target = preferred_resolvable_version
        return old_requirements unless target

        # Only use the "latest" tag's commit SHA when the chosen target version
        # is actually the latest resolvable version. This avoids attaching a
        # mismatched SHA when preferred_resolvable_version selects a different
        # version (for example, the lowest resolvable security-fix version).
        commit_sha = nil
        latest = latest_resolvable_version
        if latest && target == latest
          tag = xcode_version_resolver.latest_resolvable_version_tag
          commit_sha = tag&.commit_sha
        end

        RequirementsUpdater.new(
          requirements: old_requirements,
          target_version: target,
          xcode_mode: true,
          target_commit_sha: commit_sha
        ).updated_requirements
      end

      sig { returns(T::Array[Dependabot::DependencyRequirement]) }
      def old_requirements
        dependency.requirements
      end

      sig { returns(T::Boolean) }
      def xcode_spm_mode?
        manifest.nil? && xcode_resolved_files.any?
      end

      sig { returns(T.nilable(Dependabot::Version)) }
      def fetch_latest_version
        return fetch_xcode_latest_version if xcode_spm_mode?

        return unless git_commit_checker.pinned_ref_looks_like_version? && latest_version_tag

        tag = latest_version_tag
        return unless tag

        tag_version(tag)
      end

      sig { returns(T.nilable(Dependabot::Version)) }
      def fetch_xcode_latest_version
        # For branch-pinned or revision-only dependencies, don't report a latest version
        # since they can't be meaningfully updated to version-based pins
        return nil unless xcode_version_resolver.version_pinned?

        tag = latest_version_tag
        return unless tag

        tag_version(tag)
      end

      sig { returns(T.nilable(Dependabot::Version)) }
      def fetch_lowest_security_fix_version
        return fetch_xcode_lowest_security_fix_version if xcode_spm_mode?

        return unless git_commit_checker.pinned_ref_looks_like_version? && latest_version_tag

        tag = lowest_security_fix_version_tag
        return unless tag

        tag_version(tag)
      end

      sig { returns(T.nilable(Dependabot::Version)) }
      def fetch_xcode_lowest_security_fix_version
        xcode_version_resolver.lowest_security_fix_version
      end

      sig { returns(T.nilable(Dependabot::Version)) }
      def fetch_latest_resolvable_version
        return fetch_xcode_latest_resolvable_version if xcode_spm_mode?

        latest_resolvable_version = version_resolver_for(unlocked_requirements).latest_resolvable_version
        return current_version unless latest_resolvable_version

        Version.new(latest_resolvable_version)
      end

      sig { returns(T.nilable(Dependabot::Version)) }
      def fetch_xcode_latest_resolvable_version
        xcode_version_resolver.latest_resolvable_version
      end

      sig { returns(T.nilable(Dependabot::Version)) }
      def fetch_lowest_resolvable_security_fix_version
        return fetch_xcode_lowest_security_fix_version if xcode_spm_mode?

        lowest_resolvable_security_fix_version = version_resolver_for(
          force_lowest_security_fix_requirements
        ).latest_resolvable_version
        return unless lowest_resolvable_security_fix_version

        Version.new(lowest_resolvable_security_fix_version)
      end

      sig do
        params(requirements: T::Array[Dependabot::DependencyRequirement])
          .returns(VersionResolver)
      end
      def version_resolver_for(requirements)
        VersionResolver.new(
          dependency: dependency,
          manifest: prepare_manifest_for(requirements),
          lockfile: lockfile,
          repo_contents_path: repo_contents_path,
          credentials: credentials
        )
      end

      sig { returns(T.nilable(Dependabot::GitTagDetails)) }
      def latest_version_tag
        git_commit_checker.local_tag_for_latest_version(update_cooldown)
      end

      sig { returns(T::Array[Dependabot::DependencyRequirement]) }
      def unlocked_requirements
        NativeRequirement.map_requirements(old_requirements) do |_old_requirement|
          "\"#{dependency.version}\"...\"#{latest_version}\""
        end
      end

      sig { returns(T::Array[Dependabot::DependencyRequirement]) }
      def force_lowest_security_fix_requirements
        NativeRequirement.map_requirements(old_requirements) do |_old_requirement|
          "\"#{lowest_security_fix_version}\"...\"#{lowest_security_fix_version}\""
        end
      end

      sig do
        params(new_requirements: T::Array[Dependabot::DependencyRequirement])
          .returns(Dependabot::DependencyFile)
      end
      def prepare_manifest_for(new_requirements)
        manifest_file = T.must(manifest)

        DependencyFile.new(
          name: manifest_file.name,
          content: FileUpdater::ManifestUpdater.new(
            T.must(manifest_file.content),
            old_requirements: old_requirements,
            new_requirements: new_requirements
          ).updated_manifest_content,
          directory: manifest_file.directory
        )
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def manifest
        @manifest ||= T.let(
          dependency_files.find { |file| file.name == "Package.swift" },
          T.nilable(Dependabot::DependencyFile)
        )
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def lockfile
        @lockfile ||= T.let(
          dependency_files.find { |file| file.name == "Package.resolved" },
          T.nilable(Dependabot::DependencyFile)
        )
      end

      sig { override.returns(T::Boolean) }
      def latest_version_resolvable_with_full_unlock?
        # Full unlock checks aren't implemented for Swift (yet)
        false
      end

      sig { override.returns(T.noreturn) }
      def updated_dependencies_after_full_unlock
        raise NotImplementedError
      end

      sig { returns(Dependabot::GitCommitChecker) }
      def git_commit_checker
        @git_commit_checker ||= T.let(
          Dependabot::GitCommitChecker.new(
            dependency: dependency,
            credentials: credentials,
            ignored_versions: ignored_versions,
            raise_on_ignored: raise_on_ignored,
            consider_version_branches_pinned: true
          ),
          T.nilable(Dependabot::GitCommitChecker)
        )
      end

      sig { returns(T.nilable(Dependabot::GitTagDetails)) }
      def lowest_security_fix_version_tag
        tags = git_commit_checker.local_tags_for_allowed_versions
        find_lowest_secure_version(tags)
      end

      sig do
        params(tags: T::Array[Dependabot::GitTagDetails])
          .returns(T.nilable(Dependabot::GitTagDetails))
      end
      def find_lowest_secure_version(tags)
        relevant_versions = Dependabot::UpdateCheckers::VersionFilters.filter_vulnerable_versions(
          tags.filter_map { |tag| tag_version(tag) },
          security_advisories
        )
        relevant_tags = tags.select { |tag| (version = tag_version(tag)) && relevant_versions.include?(version) }
        relevant_tags = filter_lower_tags(relevant_tags)

        relevant_tags.min_by { |tag| T.must(tag_version(tag)) }
      end

      sig do
        params(tags_array: T::Array[Dependabot::GitTagDetails])
          .returns(T::Array[Dependabot::GitTagDetails])
      end
      def filter_lower_tags(tags_array)
        return tags_array unless current_version

        tags_array
          .select do |tag|
            version = tag_version(tag)
            version && version > current_version
          end
      end

      sig { params(tag: Dependabot::GitTagDetails).returns(T.nilable(Dependabot::Version)) }
      def tag_version(tag)
        version = tag.version
        Dependabot::Swift::Version.new(version.to_s) if version
      end

      sig { returns(XcodeVersionResolver) }
      def xcode_version_resolver
        @xcode_version_resolver ||= T.let(
          XcodeVersionResolver.new(
            dependency: dependency,
            git_commit_checker: git_commit_checker,
            security_advisories: security_advisories,
            update_cooldown: update_cooldown
          ),
          T.nilable(XcodeVersionResolver)
        )
      end

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      def xcode_resolved_files
        @xcode_resolved_files ||= T.let(
          dependency_files.select do |f|
            XcodeFileHelpers.xcode_resolved_path?(f.name) &&
              !f.support_file?
          end,
          T.nilable(T::Array[Dependabot::DependencyFile])
        )
      end
    end
  end
end

Dependabot::UpdateCheckers
  .register("swift", Dependabot::Swift::UpdateChecker)
