# typed: strong
# frozen_string_literal: true

require "dependabot/github_actions/update_checker"

module Dependabot
  module GithubActions
    class UpdateChecker
      class VersionComparator
        extend T::Sig

        MAJOR_VERSION_TAG_REGEX = %r{\A(?:.*/)?[vV]?(?<version>[0-9]+(?:\.[0-9]+)*(?:-[a-z0-9-]+(?:\.[a-z0-9-]+)*)?)\z}i
        DATE_TAG_VERSION_REGEX = /\A[12][0-9]{3}(?:0[1-9]|1[0-2])(?:0[1-9]|[12][0-9]|3[01])\z/

        sig { params(git_metadata_fetcher: Dependabot::GitMetadataFetcher).void }
        def initialize(git_metadata_fetcher:)
          @git_metadata_fetcher = git_metadata_fetcher
        end

        sig do
          params(
            release: Dependabot::GitTagDetails,
            current_ref: T.nilable(String),
            source_checker: Dependabot::GitCommitChecker
          ).returns(T::Boolean)
        end
        def downgrade?(release, current_ref, source_checker)
          current_ref ||= source_checker.dependency_source_details&.ref
          return false unless current_ref

          date_tag_downgrade = compare_date_tags(release.tag, current_ref)
          return date_tag_downgrade unless date_tag_downgrade.nil?

          current_version = version_for_current_ref(current_ref, release.tag, source_checker)
          return false unless current_version

          release_version_downgrade?(release, current_version)
        end

        sig do
          params(
            release: Dependabot::GitTagDetails,
            current_version: Gem::Version
          ).returns(T::Boolean)
        end
        def release_version_downgrade?(release, current_version)
          target_version = version_for_tag(
            release.tag,
            release.commit_sha,
            allow_unresolved_alias: false
          )
          return true if unresolved_alias_downgrade?(release.tag, release.commit_sha, target_version, current_version)

          if target_version.nil? && !parsed_tag_version(release.tag) && !date_tag_version(release.tag)
            target_version = release.version
          end

          !!(target_version && target_version < current_version)
        end

        sig do
          params(commit: String, reference_tag: String, source_checker: Dependabot::GitCommitChecker)
            .returns(T::Boolean)
        end
        def downgrade_commit?(commit, reference_tag, source_checker)
          current_ref = source_checker.dependency_source_details&.ref
          return false unless current_ref

          date_tag_downgrade = compare_date_tagged_commits(commit, current_ref, reference_tag)
          return date_tag_downgrade unless date_tag_downgrade.nil?

          current_version = version_for_current_ref(current_ref, reference_tag, source_checker)
          return false unless current_version

          full_commit = full_commit_for(commit)
          alias_prefix = version_prefix_for_commit(full_commit, reference_tag)
          target_version = version_for_commit(
            full_commit,
            reference_tag,
            version_prefix: alias_prefix
          )
          target_version = nil if alias_prefix && target_version && version_prefix_for_alias(target_version.to_s)
          return true if unresolved_alias_downgrade?(reference_tag, full_commit, target_version, current_version)

          !!(target_version && target_version < current_version)
        end

        sig do
          params(ref: String, release_tag: String, source_checker: Dependabot::GitCommitChecker)
            .returns(T.nilable(Gem::Version))
        end
        def version_for_current_ref(ref, release_tag, source_checker)
          if source_checker.pinned_ref_looks_like_commit_sha?
            return version_for_commit(full_commit_for(ref), release_tag)
          end

          tag = git_metadata_fetcher.tags_for_upload_pack.find do |candidate|
            tag_name_for_ref(candidate.name, ref) == ref
          end
          return version_for_tag(ref, tag.commit_sha) if tag

          return unless source_checker.pinned_ref_looks_like_version?

          version_for_tag(ref, source_checker.head_commit_for_local_branch(ref))
        end

        sig do
          params(
            ref: String,
            reference_tag: T.nilable(String),
            source_checker: Dependabot::GitCommitChecker
          )
            .returns(T::Boolean)
        end
        def ref_has_version_tag?(ref, reference_tag, source_checker)
          return false unless source_checker.ref_looks_like_commit_sha?(ref)
          return false unless reference_tag

          commit = full_commit_for(ref)
          return false unless commit

          git_metadata_fetcher.tags_for_upload_pack.any? do |tag|
            tag_name = tag_name_for_ref(tag.name, reference_tag)
            tag.commit_sha == commit &&
              tag_prefix(tag_name) == tag_prefix(reference_tag) &&
              parsed_tag_version(tag_name)
          end
        end

        sig { params(ref: String, other_ref: String).returns(T::Boolean) }
        def same_commit?(ref, other_ref)
          commit = full_commit_for(ref)
          !!(commit && commit == full_commit_for(other_ref))
        end

        sig do
          params(
            current_ref: String,
            updated_ref: String,
            source_checker: Dependabot::GitCommitChecker,
            finder: LatestVersionFinder
          ).returns(T.nilable(T::Boolean))
        end
        def sha_update_relevance(current_ref, updated_ref, source_checker, finder)
          return unless [current_ref, updated_ref].all? { |ref| source_checker.ref_looks_like_commit_sha?(ref) }

          unless full_commit_for(current_ref)
            return false unless git_metadata_fetcher.tags_for_upload_pack.any? do |tag|
              tag_name_for_ref(tag.name, current_ref) == current_ref
            end

            return
          end

          return false if same_commit?(current_ref, updated_ref)
          return unless source_checker.pinned_ref_looks_like_commit_sha?

          ref_has_version_tag?(current_ref, finder.latest_version_tag&.tag, source_checker)
        end

        sig do
          params(
            current_ref: T.nilable(String),
            updated_ref: T.nilable(String),
            source_checker: Dependabot::GitCommitChecker,
            finder: LatestVersionFinder,
            pin_to_sha: T::Boolean
          ).returns(T::Boolean)
        end
        def ref_update_relevance(current_ref, updated_ref, source_checker, finder, pin_to_sha)
          return false unless current_ref && updated_ref

          sha_update = sha_update_relevance(current_ref, updated_ref, source_checker, finder)
          return sha_update unless sha_update.nil?
          return false unless pin_to_sha && Dependabot::GithubActions::Version.correct?(current_ref) &&
                              !Dependabot::GithubActions::Version.path_based?(current_ref)

          source_checker.ref_looks_like_commit_sha?(updated_ref)
        end

        private

        sig { returns(Dependabot::GitMetadataFetcher) }
        attr_reader :git_metadata_fetcher

        sig do
          params(
            commit: T.nilable(String),
            reference_tag: String,
            version_prefix: T.nilable(Gem::Version)
          ).returns(T.nilable(Gem::Version))
        end
        def version_for_commit(commit, reference_tag, version_prefix: nil)
          return unless commit

          versions = versions_for_commit(commit, reference_tag, version_prefix)
          highest_matching_version(versions)
        end

        sig do
          params(
            commit: String,
            reference_tag: String,
            version_prefix: T.nilable(Gem::Version)
          ).returns(T::Array[Gem::Version])
        end
        def versions_for_commit(commit, reference_tag, version_prefix)
          git_metadata_fetcher.tags_for_upload_pack.filter_map do |tag|
            tag_name = tag_name_for_ref(tag.name, reference_tag)
            next unless tag.commit_sha == commit && tag_prefix(tag_name) == tag_prefix(reference_tag)

            version = parsed_tag_version(tag_name)
            next unless version
            if version_prefix &&
               (version.segments.length <= version_prefix.segments.length ||
                version.segments.first(version_prefix.segments.length) != version_prefix.segments)
              next
            end

            version
          end
        end

        sig { params(tag_name: String, reference_tag: String).returns(String) }
        def tag_name_for_ref(tag_name, reference_tag)
          return tag_name unless reference_tag.start_with?("tags/")

          "tags/#{tag_name}"
        end

        sig { params(versions: T::Array[Gem::Version]).returns(T.nilable(Gem::Version)) }
        def highest_matching_version(versions)
          highest_version = versions.max
          return unless highest_version
          return highest_version if highest_version.segments.length >= 3

          concrete_versions_for_prefix = versions.select do |version|
            version.segments.length >= 3 &&
              version.segments.first(highest_version.segments.length) == highest_version.segments
          end
          concrete_versions_for_prefix.max || highest_version
        end

        sig do
          params(
            tag: String,
            commit: T.nilable(String),
            allow_unresolved_alias: T::Boolean
          ).returns(T.nilable(Gem::Version))
        end
        def version_for_tag(tag, commit, allow_unresolved_alias: true)
          version = parsed_tag_version(tag)
          return unless version
          return version if version.segments.length >= 3 || version.prerelease?

          resolved_version = version_for_commit(commit, tag, version_prefix: version)
          return resolved_version if resolved_version && resolved_version.segments.length >= 3

          version if allow_unresolved_alias
        end

        sig { params(tag: String).returns(T.nilable(Gem::Version)) }
        def version_prefix_for_alias(tag)
          version = parsed_tag_version(tag)
          return unless version && version.segments.length < 3 && !version.prerelease?

          version
        end

        sig { params(commit: T.nilable(String), reference_tag: String).returns(T.nilable(Gem::Version)) }
        def version_prefix_for_commit(commit, reference_tag)
          version = version_prefix_for_alias(reference_tag)
          return unless commit && version

          alias_ref = git_metadata_fetcher.tags_for_upload_pack.find do |tag|
            tag_name_for_ref(tag.name, reference_tag) == reference_tag
          end
          version if alias_ref&.commit_sha == commit
        end

        sig do
          params(
            tag: String,
            commit: T.nilable(String),
            target_version: T.nilable(Gem::Version),
            current_version: Gem::Version
          ).returns(T::Boolean)
        end
        def unresolved_alias_downgrade?(tag, commit, target_version, current_version)
          return false if target_version

          alias_version = version_prefix_for_commit(commit, tag)
          if alias_version
            resolved_version = version_for_commit(commit, tag, version_prefix: alias_version)
            alias_version = resolved_version if resolved_version && version_prefix_for_alias(resolved_version.to_s)
          end
          alias_version ? older_alias_prefix?(alias_version, current_version) : false
        end

        sig { params(alias_version: Gem::Version, current_version: Gem::Version).returns(T::Boolean) }
        def older_alias_prefix?(alias_version, current_version)
          alias_version.segments.each_with_index do |segment, index|
            current_segment = current_version.segments[index]
            return false unless current_segment
            return false if current_version.prerelease? && index >= current_version.release.segments.length

            return segment < current_segment if segment != current_segment
          end

          false
        end

        sig { params(tag: String).returns(T.nilable(Gem::Version)) }
        def parsed_tag_version(tag)
          match = tag.match(MAJOR_VERSION_TAG_REGEX) || tag.match(Dependabot::GitCommitChecker::VERSION_REGEX)
          version = match&.[](:version)
          return unless version && !version.match?(DATE_TAG_VERSION_REGEX)
          return unless Dependabot::GithubActions::Version.correct?(version)

          Dependabot::GithubActions::Version.new(version)
        end

        sig { params(release_tag: String, current_ref: String).returns(T.nilable(T::Boolean)) }
        def compare_date_tags(release_tag, current_ref)
          release_date = date_tag_version(release_tag)
          current_date = date_tag_version(current_ref)
          return unless release_date && current_date
          return true unless comparable_tag_prefix(release_tag) == comparable_tag_prefix(current_ref)

          release_date < current_date
        end

        sig do
          params(
            candidate_commit: String,
            current_ref: String,
            reference_tag: String
          ).returns(T.nilable(T::Boolean))
        end
        def compare_date_tagged_commits(candidate_commit, current_ref, reference_tag)
          return unless date_tag_version(reference_tag)

          candidate_sha = full_commit_for(candidate_commit)
          current_sha = full_commit_for(current_ref)
          return unless candidate_sha && current_sha

          candidate_date = latest_date_tag_version_for_commit(candidate_sha, reference_tag)
          current_date = latest_date_tag_version_for_commit(current_sha, reference_tag)
          return unless candidate_date && current_date

          candidate_date < current_date
        end

        sig { params(commit: String, reference_tag: String).returns(T.nilable(String)) }
        def latest_date_tag_version_for_commit(commit, reference_tag)
          versions = git_metadata_fetcher.tags_for_upload_pack.filter_map do |tag|
            tag_name = tag_name_for_ref(tag.name, reference_tag)
            next unless tag.commit_sha == commit &&
                        comparable_tag_prefix(tag_name) == comparable_tag_prefix(reference_tag)

            date_tag_version(tag_name)
          end
          versions.max
        end

        sig { params(tag: String).returns(T.nilable(String)) }
        def comparable_tag_prefix(tag)
          tag_prefix(tag)&.delete_prefix("tags/")
        end

        sig { params(tag: String).returns(T.nilable(String)) }
        def date_tag_version(tag)
          version_match = tag.match(MAJOR_VERSION_TAG_REGEX) || tag.match(Dependabot::GitCommitChecker::VERSION_REGEX)
          version = version_match&.[](:version)
          version if version&.match?(DATE_TAG_VERSION_REGEX)
        end

        sig { params(tag: String).returns(T.nilable(String)) }
        def tag_prefix(tag)
          version_match = tag.match(MAJOR_VERSION_TAG_REGEX) || tag.match(Dependabot::GitCommitChecker::VERSION_REGEX)
          return unless version_match

          T.must(tag[0...version_match.begin(:version)]).sub(/[vV]\z/, "")
        end

        sig { params(ref: String).returns(T.nilable(String)) }
        def full_commit_for(ref)
          return ref if ref.length == 40

          matches = git_metadata_fetcher.refs_for_upload_pack.filter_map(&:commit_sha)
                                        .select { |sha| sha.start_with?(ref) }.uniq
          matches.first if matches.one?
        end
      end
    end
  end
end
