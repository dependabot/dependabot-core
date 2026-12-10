# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/clients/github_with_retries"
require "dependabot/errors"
require "dependabot/git_cooldown_date_resolver"
require "dependabot/github_actions/file_parser"
require "dependabot/github_actions/package/package_details_fetcher"
require "dependabot/github_actions/requirement"
require "dependabot/github_actions/update_checker"
require "dependabot/github_actions/helpers"
require "dependabot/github_actions/repository_cloner"
require "dependabot/package/package_latest_version_finder"
require "dependabot/shared_helpers"
require "dependabot/update_checkers/cooldown_calculation"
require "dependabot/update_checkers/version_filters"

module Dependabot
  module GithubActions
    class UpdateChecker
      class LatestVersionFinder < Dependabot::Package::PackageLatestVersionFinder
        extend T::Sig
        include Dependabot::GitCooldownDateResolver

        sig do
          params(
            dependency: Dependabot::Dependency,
            dependency_files: T::Array[Dependabot::DependencyFile],
            credentials: T::Array[Dependabot::Credential],
            ignored_versions: T::Array[String],
            security_advisories: T::Array[Dependabot::SecurityAdvisory],
            raise_on_ignored: T::Boolean,
            options: T::Hash[Symbol, T.untyped],
            cooldown_options: T.nilable(Dependabot::Package::ReleaseCooldownOptions),
            git_metadata_fetcher: T.nilable(Dependabot::GitMetadataFetcher)
          ).void
        end
        def initialize(
          dependency:,
          dependency_files:,
          credentials:,
          ignored_versions:,
          security_advisories:,
          raise_on_ignored:,
          options: {},
          cooldown_options: nil,
          git_metadata_fetcher: nil
        )
          @dependency          = dependency
          @dependency_files    = dependency_files
          @credentials         = credentials
          @ignored_versions    = ignored_versions
          @security_advisories = security_advisories
          @raise_on_ignored    = raise_on_ignored
          @options             = options
          @cooldown_options = cooldown_options
          @git_metadata_fetcher = git_metadata_fetcher

          @git_helper = T.let(git_helper, Dependabot::GithubActions::Helpers::Githelper)
          super(
            dependency: dependency,
            dependency_files: dependency_files,
            credentials: credentials,
            ignored_versions: ignored_versions,
            security_advisories: security_advisories,
            raise_on_ignored: raise_on_ignored,
            options: options,
            cooldown_options: cooldown_options
          )
        end

        sig { returns(Dependabot::Dependency) }
        attr_reader :dependency

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig { returns(T.nilable(Dependabot::Package::ReleaseCooldownOptions)) }
        attr_reader :cooldown_options

        sig { returns(T::Array[String]) }
        attr_reader :ignored_versions

        sig { returns(T::Array[Dependabot::SecurityAdvisory]) }
        attr_reader :security_advisories

        sig { returns(T::Boolean) }
        attr_reader :raise_on_ignored

        sig { override.returns(T.nilable(Dependabot::Package::PackageDetails)) }
        def package_details; end

        sig { returns(T.nilable(T.any(Dependabot::Version, String))) }
        def latest_release_version
          release = available_release
          return nil unless release

          Dependabot.logger.info("Available release version/ref is #{release}")

          release = cooldown_filter(release)
          if release.nil?
            Dependabot.logger.info("Returning current version/ref (no viable filtered release) #{current_version}")
            return current_version
          end

          release
        end

        sig { params(source_url: String, source_ref: String).returns(T.nilable(String)) }
        def latest_commit_for_source(source_url, source_ref)
          T.must(package_details_fetcher).latest_commit_for_source(source_url, source_ref)
        end

        sig { params(commit: String).returns(T::Boolean) }
        def branch_commit_in_cooldown?(commit)
          return false unless cooldown_options&.included?(dependency.name)

          date = begin
            fetch_date_from_git(nil, commit_sha: commit)
          rescue StandardError => e
            Dependabot.logger.warn(
              "Error (github actions) while checking release date for #{dependency.name}: #{e.message}"
            )
            return false
          end
          check_if_version_in_cooldown_period?(date)
        end

        sig { returns(T.nilable(Dependabot::GithubActions::Package::ReleaseCandidate)) }
        def lowest_security_fix_release
          lowest_security_fix_releases.first
        end

        sig { returns(T::Array[Dependabot::GithubActions::Package::ReleaseCandidate]) }
        def lowest_security_fix_releases
          available_security_fix_releases
        end

        sig { returns(T.nilable(Dependabot::GitTagDetails)) }
        def latest_version_tag
          available_latest_version_tag
        end

        sig { returns(T.nilable(Dependabot::GitTagDetails)) }
        def latest_version_tag_respecting_cooldown
          return @latest_version_tag_respecting_cooldown if defined?(@latest_version_tag_respecting_cooldown)

          @latest_version_tag_respecting_cooldown = T.let(
            begin
              selected_release = latest_release_version
              if selected_release.nil? || selected_release.is_a?(String)
                nil
              else
                latest_tag = available_latest_version_tag
                if latest_tag&.version == selected_release
                  latest_tag
                else
                  tag_for_version(selected_release)
                end
              end
            end,
            T.nilable(Dependabot::GitTagDetails)
          )
        end

        sig { params(source_checker: Dependabot::GitCommitChecker).returns(T.nilable(Dependabot::GitTagDetails)) }
        def latest_version_tag_for_pinned_sha_respecting_cooldown(source_checker)
          return unless source_checker.local_tag_for_pinned_sha

          latest_version_tag_respecting_cooldown
        end

        sig { override.returns(T.nilable(String)) }
        def cooldown_source_url
          @git_helper.git_commit_checker.dependency_source_details&.url
        end

        sig { override.returns(T::Array[Dependabot::Credential]) }
        def cooldown_credentials
          @credentials
        end

        private

        sig { returns(T.nilable(Dependabot::GithubActions::Package::PackageDetailsFetcher)) }
        def package_details_fetcher
          @package_details_fetcher ||= T.let(
            Dependabot::GithubActions::Package::PackageDetailsFetcher
                        .new(
                          dependency: dependency,
                          credentials: credentials,
                          ignored_versions: ignored_versions,
                          raise_on_ignored: raise_on_ignored,
                          security_advisories: security_advisories,
                          git_metadata_fetcher: @git_metadata_fetcher
                        ),
            T.nilable(Dependabot::GithubActions::Package::PackageDetailsFetcher)
          )
        end

        sig { returns(T.nilable(T.any(Dependabot::Version, String))) }
        def available_release
          @available_release = T.let(
            T.must(package_details_fetcher).release_list_for_git_dependency,
            T.nilable(T.any(Dependabot::Version, String))
          )
        end

        sig { returns(T::Array[Dependabot::GithubActions::Package::ReleaseCandidate]) }
        def available_security_fix_releases
          @available_security_fix_releases ||= T.let(
            T.must(package_details_fetcher).lowest_security_fix_version_tags,
            T.nilable(T::Array[Dependabot::GithubActions::Package::ReleaseCandidate])
          )
        end

        sig { returns(T.nilable(Dependabot::GitTagDetails)) }
        def available_latest_version_tag
          @latest_version_tag = T.let(
            T.must(package_details_fetcher).latest_version_tag,
            T.nilable(Dependabot::GitTagDetails)
          )
        end

        sig { override.returns(T::Boolean) }
        def cooldown_enabled?
          true
        end

        sig do
          params(release: T.nilable(T.any(Dependabot::Version, String)))
            .returns(T.nilable(T.any(Dependabot::Version, String)))
        end
        def cooldown_filter(release)
          return release unless cooldown_enabled?
          return release unless cooldown_options

          Dependabot.logger.info("Initializing cooldown filter")

          # If the proposed release is a commit SHA (String), check its date against cooldown
          if release.is_a?(String)
            Dependabot.logger.info("Checking cooldown for commit SHA: #{release}")
            return release unless check_if_version_in_cooldown_period?(commit_metadata_details)

            # Proposed SHA is in cooldown; for a SHA-based proposal, return nil (don't fall back to tags)
            Dependabot.logger.info("Proposed commit SHA is in cooldown, returning nil")
            return nil
          end

          # For version tag proposals, fetch all allowed versions with release dates (single clone)
          # This reuses a single GitCommitChecker instance within package_details_fetcher
          allowed_versions_with_dates = T.must(package_details_fetcher).allowed_version_tags_with_release_dates
          tags_in_cooldown = Set.new(select_version_tags_in_cooldown_period(allowed_versions_with_dates))
          return release if tags_in_cooldown.empty?

          # Only consider tags with the same precision as the pinned ref, so a `v1` style
          # pin falls back to another major-only tag rather than being rewritten to a fully
          # qualified version such as `v1.5.5`.
          candidates = tags_matching_pinned_precision(allowed_versions_with_dates)

          # Walk through the candidate version tags in descending order (newest first)
          # and return the first one NOT in cooldown
          candidates.each do |tag_info|
            tag_name = tag_info.tag
            next if tags_in_cooldown.include?(tag_name)

            version = tag_info.version
            # Candidates are sorted descending, so once we drop below the pinned version
            # every remaining candidate would be a downgrade.
            break if pinned_version && version < pinned_version

            # Found a version not in cooldown, return it
            Dependabot.logger.info("Found acceptable version outside cooldown: #{version}")
            return version
          end

          # All versions are in cooldown, return nil to fallback to current version
          Dependabot.logger.info("All versions are in cooldown period, returning current version")
          nil
        end

        # Tags whose version has the same number of segments as the currently pinned
        # version. Returns every tag when the pin isn't a version we can reason about
        # (e.g. a commit SHA), since precision has no meaning in that case.
        sig do
          params(tags: T::Array[Dependabot::GithubActions::Package::ReleaseCandidate])
            .returns(T::Array[Dependabot::GithubActions::Package::ReleaseCandidate])
        end
        def tags_matching_pinned_precision(tags)
          pinned = pinned_version
          return tags unless pinned

          pinned_precision = precision(pinned.to_s)
          tags.select { |tag_info| precision(tag_info.version.to_s) == pinned_precision }
        end

        # Resolves a version back to its tag. Versions compare equal across precisions
        # (`2` == `2.0.0`), so tags matching the pinned precision are preferred to avoid
        # rewriting e.g. a `v2` pin to `v2.0.0`.
        sig { params(version: Dependabot::Version).returns(T.nilable(Dependabot::GitTagDetails)) }
        def tag_for_version(version)
          all_tags = T.must(package_details_fetcher).allowed_version_tags_with_release_dates
          matching_precision = tags_matching_pinned_precision(all_tags)

          candidate = matching_precision.find { |tag| tag.version == version } ||
                      all_tags.find { |tag| tag.version == version }
          candidate&.details
        end

        sig { returns(T.nilable(Dependabot::Version)) }
        def pinned_version
          version = dependency.version
          return nil unless version && Dependabot::GithubActions::Version.correct?(version)

          Dependabot::GithubActions::Version.new(version)
        end

        sig { params(version: String).returns(Integer) }
        def precision(version)
          version.split(".").length
        end

        sig do
          params(
            tags_with_dates: T.nilable(
              T.any(
                T::Array[Dependabot::GitTagWithDetail],
                T::Array[Dependabot::GithubActions::Package::ReleaseCandidate]
              )
            )
          ).returns(T::Array[String])
        end
        def select_version_tags_in_cooldown_period(tags_with_dates = nil)
          tags_to_check = tags_with_dates || T.must(package_details_fetcher).fetch_tag_and_release_date
          in_cooldown = tags_to_check.select do |tag|
            check_if_version_in_cooldown_period?(tag.release_date)
          end
          in_cooldown.map(&:tag)
        rescue StandardError => e
          Dependabot.logger.error("Error checking if version is in cooldown (using empty filter): #{e.message}")
          []
        end

        # Returns the release date for the latest version tag.
        # Priority: GitHub Release published_at > tag creation date > commit date.
        # This ensures re-tagged or republished releases are evaluated based on
        # when they were actually made available.
        sig { returns(T.nilable(String)) }
        def commit_metadata_details
          @commit_metadata_details ||= T.let(
            resolve_commit_metadata_details,
            T.nilable(String)
          )
        end

        sig { returns(T.nilable(String)) }
        def resolve_commit_metadata_details
          # First, try GitHub Release published_at via Octokit
          tag_name = latest_version_tag&.tag
          normalized_tag = tag_name ? normalize_tag_name(tag_name) : nil
          if normalized_tag
            release_date = github_release_published_at(normalized_tag)
            if release_date
              Dependabot.logger.info("Found release date from GitHub Release: #{release_date}")
              return release_date.iso8601
            end
          end

          # Fallback to git-based date detection
          fetch_date_from_git(normalized_tag)
        rescue StandardError => e
          msg = "Error (github actions) while checking release date for #{dependency.name}: #{e.message}"
          Dependabot.logger.warn(msg)
          nil
        end

        sig { params(tag_name: T.nilable(String), commit_sha: T.nilable(String)).returns(T.nilable(String)) }
        def fetch_date_from_git(tag_name, commit_sha: nil)
          url = cooldown_source_url
          source = T.must(Source.from_url(url))

          SharedHelpers.in_a_temporary_directory(File.dirname(source.repo)) do |temp_dir|
            repo_contents_path = File.join(temp_dir, File.basename(source.repo))

            RepositoryCloner.clone(url: T.must(url), path: repo_contents_path, bare: true)
            Dir.chdir(repo_contents_path) do
              date = if tag_name
                       tag_date = SharedHelpers.run_shell_command(
                         "git for-each-ref --format=\"%(creatordate:iso)\" " \
                         "\"refs/tags/#{tag_name}\"",
                         fingerprint: "git for-each-ref --format=\"%(creatordate:iso)\" \"refs/tags/<tag_name>\""
                       ).strip
                       tag_date.empty? ? nil : tag_date
                     end

              # --no-mailmap: in a bare repository git log otherwise reads .mailmap from HEAD's tree,
              # which a tree:0 clone would have to fetch from the remote.
              date ||= SharedHelpers.run_shell_command(
                "git log -1 --no-mailmap --format=\"%cd\" --date=iso #{commit_sha || commit_ref}",
                fingerprint: "git log -1 --no-mailmap --format=\"%cd\" --date=iso <commit_ref>"
              ).strip

              Dependabot.logger.info("Found release date : #{Time.parse(date)}")
              date
            end
          end
        end

        sig { params(release_date: T.nilable(String)).returns(T::Boolean) }
        def check_if_version_in_cooldown_period?(release_date)
          return false unless release_date&.length&.positive?
          return false unless cooldown_options
          return false unless T.must(cooldown_options).included?(dependency.name)

          release_time = Time.parse(T.must(release_date))
          cooldown_days = T.must(cooldown_options).default_days

          is_in_cooldown = Dependabot::UpdateCheckers::CooldownCalculation.within_cooldown_window?(
            release_time,
            cooldown_days
          )

          passed_seconds = Time.now.to_i - release_time.to_i
          days_since = passed_seconds / Dependabot::UpdateCheckers::CooldownCalculation::DAY_IN_SECONDS
          Dependabot.logger.info(
            "Days since release : #{days_since} (cooldown days #{cooldown_days})"
          )

          is_in_cooldown
        rescue StandardError => e
          Dependabot.logger.debug("Error parsing release date: #{e.message}")
          false
        end

        sig { returns(String) }
        def commit_ref
          T.must(latest_version_tag&.commit_sha)
        end

        sig { returns(T.nilable(T.any(Dependabot::Version, String))) }
        def current_version
          return dependency.source_string("ref", allowed_types: ["git"]) if release_type_sha?

          T.let(dependency.numeric_version, T.nilable(Dependabot::Version))
        end

        sig { returns(T::Boolean) }
        def release_type_sha?
          available_release.is_a?(String)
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
