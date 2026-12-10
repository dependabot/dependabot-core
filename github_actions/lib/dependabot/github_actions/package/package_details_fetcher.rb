# typed: strong
# frozen_string_literal: true

require "json"
require "nokogiri"
require "sorbet-runtime"
require "time"

require "dependabot/errors"
require "dependabot/git_tag_with_detail"
require "dependabot/github_actions/containing_branch_finder"
require "dependabot/github_actions/helpers"
require "dependabot/github_actions/package/release_candidate"
require "dependabot/github_actions/repository_cloner"
require "dependabot/github_actions/requirement"
require "dependabot/github_actions/update_checker"
require "dependabot/github_actions/version"
require "dependabot/package/package_details"
require "dependabot/package/package_release"
require "dependabot/registry_client"
require "dependabot/shared_helpers"
require "dependabot/source"

module Dependabot
  module GithubActions
    module Package
      class PackageDetailsFetcher
        extend T::Sig

        sig do
          params(
            dependency: Dependabot::Dependency,
            credentials: T::Array[Dependabot::Credential],
            ignored_versions: T::Array[String],
            raise_on_ignored: T::Boolean,
            security_advisories: T::Array[Dependabot::SecurityAdvisory],
            git_metadata_fetcher: T.nilable(Dependabot::GitMetadataFetcher),
            branch_head_cache: T.nilable(T.proc.params(path: String, source_url: String).void)
          ).void
        end
        def initialize(
          dependency:,
          credentials:,
          ignored_versions: [],
          raise_on_ignored: false,
          security_advisories: [],
          git_metadata_fetcher: nil,
          branch_head_cache: nil
        )
          @dependency = dependency
          @credentials = credentials
          @raise_on_ignored = raise_on_ignored
          @ignored_versions = ignored_versions
          @security_advisories = security_advisories
          @git_metadata_fetcher = git_metadata_fetcher
          @branch_head_cache = branch_head_cache
          @lowest_security_fix_version_tags = T.let(
            nil,
            T.nilable(T::Array[ReleaseCandidate])
          )

          @git_helper = T.let(git_helper, Dependabot::GithubActions::Helpers::Githelper)
        end

        sig { returns(Dependabot::Dependency) }
        attr_reader :dependency

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig { returns(T::Array[String]) }
        attr_reader :ignored_versions

        sig { returns(T::Boolean) }
        attr_reader :raise_on_ignored

        sig { returns(T::Array[Dependabot::SecurityAdvisory]) }
        attr_reader :security_advisories

        # rubocop:disable Metrics/PerceivedComplexity
        sig { returns(T.nilable(T.any(Dependabot::Version, String))) }
        def release_list_for_git_dependency
          # TODO: Support Docker sources
          return unless git_dependency?
          return current_commit unless git_commit_checker.pinned?

          # If the dependency is pinned to a tag that looks like a version then
          # we want to update that tag.
          if git_commit_checker.pinned_ref_looks_like_version? && latest_version_tag
            latest_version = T.must(latest_version_tag).version
            return unless latest_version.is_a?(Dependabot::Version)
            return current_version if shortened_semver_eq?(dependency.version, latest_version.to_s)

            return latest_version
          end

          if git_commit_checker.pinned_ref_looks_like_commit_sha? && latest_version_tag
            latest_version = T.must(latest_version_tag).version
            return unless latest_version.is_a?(Dependabot::Version)
            return latest_commit_for_pinned_ref unless git_commit_checker.local_tag_for_pinned_sha

            return latest_version
          end

          # If the dependency is pinned to a tag that doesn't look like a
          # version or a commit SHA then there's nothing we can do.
          nil
        end
        # rubocop:enable Metrics/PerceivedComplexity

        sig { returns(T.nilable(ReleaseCandidate)) }
        def lowest_security_fix_version_tag
          lowest_security_fix_version_tags.first
        end

        sig { returns(T::Array[ReleaseCandidate]) }
        def lowest_security_fix_version_tags
          # TODO: Support Docker sources
          return [] unless git_dependency?

          @lowest_security_fix_version_tags ||= T.let(
            begin
              tags_matching_precision = git_commit_checker.local_tags_for_allowed_versions_matching_existing_precision
              matching_precision_fixes = find_secure_versions(tags_matching_precision)
              tags = git_commit_checker.local_tags_for_allowed_versions
              (matching_precision_fixes + find_secure_versions(tags)).uniq(&:tag)
            end,
            T.nilable(T::Array[ReleaseCandidate])
          )
          @lowest_security_fix_version_tags
        end

        sig { returns(T.nilable(Dependabot::GitTagDetails)) }
        def latest_version_tag
          @latest_version_tag ||= T.let(
            begin
              return git_commit_checker.local_tag_for_latest_version if dependency.version.nil?

              ref = git_commit_checker.local_ref_for_latest_version_matching_existing_precision
              return ref if ref&.version && T.must(ref.version) > current_version

              lower_precision_ref = git_commit_checker.local_ref_for_latest_version_lower_precision
              # Keep the matching-precision ref when no newer lower-precision tag exists
              return ref if ref&.version == current_version &&
                            (lower_precision_ref.nil? || T.must(lower_precision_ref.version) <= current_version)

              lower_precision_ref
            end,
            T.nilable(Dependabot::GitTagDetails)
          )
        end

        sig { returns(T::Array[Dependabot::GitTagWithDetail]) }
        def fetch_tag_and_release_date
          allowed_version_tags = git_commit_checker.allowed_version_tags
          allowed_tag_names = Set.new(allowed_version_tags.map(&:name))

          # Use the shared GitCommitChecker#refs_for_tag_with_detail to fetch all tags
          # with release dates in a single clone (instead of one clone per tag)
          all_refs_with_detail = git_commit_checker.refs_for_tag_with_detail

          result = all_refs_with_detail.select do |ref|
            allowed_tag_names.include?(ref.tag)
          end

          # Log an error if we couldn't fetch any release dates
          if result.empty? && allowed_version_tags.any?
            Dependabot.logger.error("Error fetching tag and release date: unable to fetch for allowed tags")
          end

          result
        rescue StandardError => e
          Dependabot.logger.error("Error fetching tag and release date: #{e.message}")
          []
        end

        sig { returns(T::Array[ReleaseCandidate]) }
        def allowed_version_tags_with_release_dates
          allowed_version_tags = git_commit_checker.local_tags_for_allowed_versions
          tag_to_release_date = T.let({}, T::Hash[String, T.nilable(String)])

          # Build a map of tag names to release dates for quick lookup
          fetch_tag_and_release_date.each do |git_tag_with_detail|
            tag_to_release_date[git_tag_with_detail.tag] = git_tag_with_detail.release_date
          end

          # Combine version info with release dates and sort by version descending
          result = allowed_version_tags.map do |tag|
            ReleaseCandidate.from_details(tag, release_date: tag_to_release_date[tag.tag])
          end

          # Sort by version descending (newest first)
          result.sort_by(&:version).reverse
        end

        sig do
          params(
            source_url: String,
            source_ref: String,
            block: T.nilable(T.proc.returns(T.nilable(String)))
          ).returns(T.nilable(String))
        end
        def latest_commit_for_source(source_url, source_ref, &block)
          requirement = dependency.requirements.first
          return unless requirement &&
                        [requirement.source_string("url"), requirement.source_string("ref")] == [source_url, source_ref]

          latest_commit_for_pinned_ref(&block)
        end

        private

        sig { returns(Dependabot::GitCommitChecker) }
        def git_commit_checker
          @git_commit_checker ||= T.let(
            @git_helper.git_commit_checker,
            T.nilable(Dependabot::GitCommitChecker)
          )
        end

        sig { returns(T.nilable(String)) }
        def current_commit
          git_commit_checker.head_commit_for_current_branch
        end

        sig { params(base: T.nilable(String), other: String).returns(T::Boolean) }
        def shortened_semver_eq?(base, other)
          return false unless base

          base_split = base.split(".")
          other_split = other.split(".")
          return false unless base_split.length <= other_split.length

          other_split[0..(base_split.length - 1)] == base_split
        end

        sig { returns(T.nilable(Dependabot::Version)) }
        def current_version
          @current_version ||= T.let(dependency.numeric_version, T.nilable(Dependabot::Version))
        end

        sig { params(block: T.nilable(T.proc.returns(T.nilable(String)))).returns(T.nilable(String)) }
        def latest_commit_for_pinned_ref(&block)
          @latest_commit_for_pinned_ref ||= T.let(
            begin
              head_commit_for_ref_sha = git_commit_checker.head_commit_for_pinned_ref
              if head_commit_for_ref_sha
                head_commit_for_ref_sha
              elsif block
                yield
              else
                url = git_commit_checker.dependency_source_details&.url
                source = T.must(Source.from_url(url))

                SharedHelpers.in_a_temporary_directory(File.dirname(source.repo)) do |temp_dir|
                  repo_contents_path = File.join(temp_dir, File.basename(source.repo))

                  RepositoryCloner.clone(url: T.must(url), path: repo_contents_path)
                  @branch_head_cache&.call(repo_contents_path, T.must(url))

                  Dir.chdir(repo_contents_path) do
                    ref_branch = ContainingBranchFinder.find(
                      T.must(git_commit_checker.dependency_source_details&.ref)
                    )
                    git_commit_checker.head_commit_for_local_branch(ref_branch) if ref_branch
                  end
                end
              end
            end,
            T.nilable(String)
          )
        end

        sig { params(tags: T::Array[Dependabot::GitTagDetails]).returns(T::Array[ReleaseCandidate]) }
        def find_secure_versions(tags)
          candidates = tags.map { |tag| ReleaseCandidate.from_details(tag) }
          relevant_tags = candidates.reject do |candidate|
            security_advisories.any? { |advisory| advisory.vulnerable?(candidate.version) }
          end

          filter_lower_tags(relevant_tags).sort_by(&:version)
        end

        sig do
          params(tags_array: T::Array[ReleaseCandidate]).returns(T::Array[ReleaseCandidate])
        end
        def filter_lower_tags(tags_array)
          return tags_array unless current_version

          tags_array.select { |tag| tag.version > current_version }
        end

        sig { returns(T::Boolean) }
        def git_dependency?
          git_commit_checker.git_dependency?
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
            git_metadata_fetcher: @git_metadata_fetcher
          )
        end
      end
    end
  end
end
