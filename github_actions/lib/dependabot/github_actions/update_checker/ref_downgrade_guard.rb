# typed: strong
# frozen_string_literal: true

require "dependabot/github_actions/update_checker"

module Dependabot
  module GithubActions
    class UpdateChecker < Dependabot::UpdateCheckers::Base
      class RefDowngradeGuard
        extend T::Sig

        sig do
          params(
            git_metadata_fetcher: Dependabot::GitMetadataFetcher,
            version_class: T.class_of(Dependabot::Version)
          ).void
        end
        def initialize(git_metadata_fetcher:, version_class:)
          @git_metadata_fetcher = git_metadata_fetcher
          @version_class = version_class
        end

        sig do
          params(
            source_checker: Dependabot::GitCommitChecker,
            current_ref: T.nilable(String),
            target_tag: Dependabot::GitTagDetails
          ).returns(T::Boolean)
        end
        def downgrade?(source_checker, current_ref, target_tag)
          return false unless current_ref

          current_version_ref = tagged_version_for_ref(source_checker, current_ref, target_tag.tag)
          return false unless current_version_ref && @version_class.correct?(current_version_ref)

          target_commit_sha = target_tag.commit_sha
          if target_commit_sha && floating_tag?(target_tag.tag)
            target_version_ref = version_tag_for_sha(target_commit_sha, target_tag.tag)
          end
          target_version_ref ||= target_tag.tag
          return false unless @version_class.correct?(target_version_ref)

          @version_class.new(current_version_ref) > @version_class.new(target_version_ref)
        end

        private

        sig do
          params(
            source_checker: Dependabot::GitCommitChecker,
            ref: String,
            target_tag: String
          ).returns(T.nilable(String))
        end
        def tagged_version_for_ref(source_checker, ref, target_tag)
          ref_sha = if source_checker.pinned_ref_looks_like_commit_sha?
                      ref
                    elsif source_checker.pinned_ref_looks_like_version?
                      tag = @git_metadata_fetcher.tags_for_upload_pack.find { |tag| tag.name == ref }
                      tag&.commit_sha || @git_metadata_fetcher.head_commit_for_ref(ref)
                    end
          return unless ref_sha

          version_tag_for_sha(ref_sha, target_tag)
        end

        sig { params(commit_sha: String, target_tag: String).returns(T.nilable(String)) }
        def version_tag_for_sha(commit_sha, target_tag)
          tags = @git_metadata_fetcher.tags_for_upload_pack.filter_map do |ref|
            ref.name if ref.commit_sha == commit_sha && @version_class.correct?(ref.name) &&
                        same_tag_prefix?(ref.name, target_tag)
          end
          tags.max_by { |tag| @version_class.new(tag) }
        end

        sig { params(tag: String, other_tag: String).returns(T::Boolean) }
        def same_tag_prefix?(tag, other_tag)
          tag_prefix = tag.gsub(Dependabot::GitCommitChecker::VERSION_REGEX, "")
          other_prefix = other_tag.gsub(Dependabot::GitCommitChecker::VERSION_REGEX, "")
          return true if tag_prefix == other_prefix

          normalize_v_prefix(tag_prefix) == normalize_v_prefix(other_prefix)
        end

        sig { params(tag: String).returns(T::Boolean) }
        def floating_tag?(tag)
          version = tag.match(Dependabot::GitCommitChecker::VERSION_REGEX)&.[](:version)
          !!(version && version.split(".").length < 3)
        end

        sig { params(prefix: String).returns(String) }
        def normalize_v_prefix(prefix)
          prefix.length > 1 ? prefix.gsub(/v$/i, "") : prefix.gsub(/^v$/i, "")
        end
      end
    end
  end
end
