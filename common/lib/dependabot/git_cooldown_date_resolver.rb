# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/github_releases_lookup"
require "dependabot/shared_helpers"

module Dependabot
  # Shared logic for resolving release dates from git-based sources for cooldown
  # purposes. Used by ecosystems that rely on git tags (pre-commit, GitHub Actions)
  # rather than package registries.
  #
  # Priority: GitHub Release published_at > tag creation date (for-each-ref) > commit date.
  #
  # Including classes must implement `github_releases_lookup`, which returns the
  # GitHub Releases for the dependency's git source.
  module GitCooldownDateResolver
    extend T::Sig
    extend T::Helpers

    abstract!

    sig { abstract.returns(Dependabot::GithubReleasesLookup) }
    def github_releases_lookup; end

    # Resolves the best available date for a candidate tag.
    # Priority: GitHub Release published_at > tag creation date > commit date.
    sig { params(tag_name: String, commit_sha: String).returns(Time) }
    def resolve_candidate_date(tag_name, commit_sha)
      published_at = github_releases_lookup.find_by_tag(tag_name)&.published_at
      return published_at if published_at

      tag_creation_date(tag_name, commit_sha)
    end

    # Looks up the GitHub Release published_at date for a given tag name.
    # Returns nil if no release exists for this tag.
    sig { params(tag_name: String).returns(T.nilable(Time)) }
    def github_release_published_at(tag_name)
      github_releases_lookup.find_by_tag(tag_name)&.published_at
    rescue StandardError => e
      Dependabot.logger.debug("Error fetching GitHub release date for #{tag_name}: #{e.message}")
      nil
    end

    # Returns the tag creation date for cooldown purposes (used inside bare clone).
    # Priority: tag creation date from for-each-ref > commit date fallback.
    sig { params(tag_name: String, commit_sha: String).returns(Time) }
    def tag_creation_date(tag_name, commit_sha)
      tag_date_str = SharedHelpers.run_shell_command(
        "git for-each-ref --format=\"%(creatordate:iso)\" \"refs/tags/#{tag_name}\"",
        fingerprint: "git for-each-ref --format=\"%(creatordate:iso)\" \"refs/tags/<tag_name>\""
      ).strip

      if tag_date_str.empty?
        tag_date_str = SharedHelpers.run_shell_command(
          "git show --no-patch --format=\"%cd\" --date=iso #{commit_sha}",
          fingerprint: "git show --no-patch --format=\"%cd\" --date=iso <commit_sha>"
        ).strip
      end

      Time.parse(tag_date_str)
    end
  end
end
