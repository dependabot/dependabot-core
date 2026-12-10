# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/clients/github_with_retries"
require "dependabot/source"
require "dependabot/credential"

module Dependabot
  module MetadataFinders
    class Base
      extend T::Sig
      extend T::Helpers

      require "dependabot/metadata_finders/base/changelog_finder"
      require "dependabot/metadata_finders/base/release_finder"
      require "dependabot/metadata_finders/base/commits_finder"

      PACKAGE_MANAGERS_WITH_RELIABLE_DIRECTORIES = %w(bun npm_and_yarn pub).freeze

      sig { returns(Dependabot::Dependency) }
      attr_reader :dependency

      sig { returns(T::Array[Dependabot::Credential]) }
      attr_reader :credentials

      sig do
        params(
          dependency: Dependabot::Dependency,
          credentials: T::Array[Dependabot::Credential]
        )
          .void
      end
      def initialize(dependency:, credentials:)
        @dependency = dependency
        @credentials = credentials
      end

      sig { returns(T.nilable(String)) }
      def source_url
        if reliable_source_directory?
          source&.url_with_directory
        else
          source&.url
        end
      end

      sig { returns(T.nilable(String)) }
      def homepage_url
        source_url
      end

      sig { returns(T.nilable(String)) }
      def changelog_url
        @changelog_finder ||= T.let(
          ChangelogFinder.new(
            dependency: dependency,
            source: content_source,
            credentials: credentials,
            suggested_changelog_url: content_suggested_changelog_url
          ),
          T.nilable(ChangelogFinder)
        )
        @changelog_finder.changelog_url
      end

      sig { returns(T.nilable(String)) }
      def changelog_text
        @changelog_finder ||= T.let(
          ChangelogFinder.new(
            dependency: dependency,
            source: content_source,
            credentials: credentials,
            suggested_changelog_url: content_suggested_changelog_url
          ),
          T.nilable(ChangelogFinder)
        )
        @changelog_finder.changelog_text
      end

      sig { returns(T.nilable(String)) }
      def upgrade_guide_url
        @changelog_finder ||= T.let(
          ChangelogFinder.new(
            dependency: dependency,
            source: content_source,
            credentials: credentials,
            suggested_changelog_url: content_suggested_changelog_url
          ),
          T.nilable(ChangelogFinder)
        )
        @changelog_finder.upgrade_guide_url
      end

      sig { returns(T.nilable(String)) }
      def upgrade_guide_text
        @changelog_finder ||= T.let(
          ChangelogFinder.new(
            dependency: dependency,
            source: content_source,
            credentials: credentials,
            suggested_changelog_url: content_suggested_changelog_url
          ),
          T.nilable(ChangelogFinder)
        )
        @changelog_finder.upgrade_guide_text
      end

      sig { returns(T.nilable(String)) }
      def releases_url
        @release_finder ||= T.let(
          ReleaseFinder.new(
            dependency: dependency,
            source: content_source,
            credentials: credentials
          ),
          T.nilable(ReleaseFinder)
        )
        @release_finder.releases_url
      end

      sig { returns(T.nilable(String)) }
      def releases_text
        @release_finder ||= T.let(
          ReleaseFinder.new(
            dependency: dependency,
            source: content_source,
            credentials: credentials
          ),
          T.nilable(ReleaseFinder)
        )
        @release_finder.releases_text
      end

      sig { returns(T.nilable(String)) }
      def commits_url
        @commits_finder ||= T.let(
          CommitsFinder.new(
            dependency: dependency,
            source: content_source,
            credentials: credentials
          ),
          T.nilable(CommitsFinder)
        )
        @commits_finder.commits_url
      end

      sig { returns(T::Array[T::Hash[Symbol, String]]) }
      def commits
        @commits_finder ||= T.let(
          CommitsFinder.new(
            dependency: dependency,
            source: content_source,
            credentials: credentials
          ),
          T.nilable(CommitsFinder)
        )
        @commits_finder.commits
      end

      sig { overridable.returns(T.nilable(String)) }
      def maintainer_changes
        nil
      end

      sig { overridable.returns(T.nilable(String)) }
      def install_script_changes
        nil
      end

      sig { overridable.returns(T.nilable(String)) }
      def attestation_changes
        nil
      end

      private

      sig { overridable.returns(T.nilable(String)) }
      def suggested_changelog_url
        nil
      end

      sig { returns(T.nilable(Dependabot::Source)) }
      def source
        return @source if defined?(@source)

        @source = T.let(look_up_source, T.nilable(Dependabot::Source))
      end

      sig { overridable.returns(T.nilable(Dependabot::Source)) }
      def look_up_source
        raise NotImplementedError
      end

      # Whether the source (and suggested changelog URL) could have been chosen
      # by package metadata, such as a registry's repository field, which the
      # package publisher controls rather than the repository being updated.
      # Finders whose source always comes from the repository being updated
      # (e.g. a git URL in its manifest) override this to return false.
      sig { overridable.returns(T::Boolean) }
      def source_from_package_metadata?
        true
      end

      # The source to read changelogs, release notes and commits from. Package
      # metadata can name a private repository that this job's credentials can
      # read, so its content is only used when the repository is public on
      # github.com. Other hosts can't be shown to be publicly readable.
      sig { returns(T.nilable(Dependabot::Source)) }
      def content_source
        return @content_source if defined?(@content_source)

        candidate = source
        @content_source = T.let(
          candidate && content_readable?(candidate) ? candidate : nil,
          T.nilable(Dependabot::Source)
        )
      end

      sig { returns(T.nilable(String)) }
      def content_suggested_changelog_url
        return @content_suggested_changelog_url if defined?(@content_suggested_changelog_url)

        url = suggested_changelog_url&.split("#")&.first
        @content_suggested_changelog_url = T.let(
          url && suggested_changelog_readable?(url) ? url : nil,
          T.nilable(String)
        )
      end

      sig { params(url: String).returns(T::Boolean) }
      def suggested_changelog_readable?(url)
        return true unless source_from_package_metadata?

        # Package metadata sometimes leaves the scheme off, e.g. "github.com/org/repo/..."
        absolute_url = url.match?(%r{\A[a-z][a-z0-9+.-]*://}i) ? url : "https://#{url.delete_prefix('//')}"
        return false unless URI.parse(absolute_url).host&.downcase == "github.com"

        suggested_source = Source.from_url(url)
        !suggested_source.nil? && content_readable?(suggested_source)
      rescue URI::InvalidURIError
        false
      end

      sig { params(candidate: Dependabot::Source).returns(T::Boolean) }
      def content_readable?(candidate)
        return true unless source_from_package_metadata?

        safe_directory?(candidate.directory) && public_repository?(candidate)
      end

      # The directory is interpolated into GitHub API paths, so a segment like
      # `..` could point the request at a different repository.
      sig { params(directory: T.nilable(String)).returns(T::Boolean) }
      def safe_directory?(directory)
        return true if directory.nil?
        return false if directory.match?(/[%\\]/)

        directory.split("/").none?("..")
      end

      sig { params(candidate: Dependabot::Source).returns(T::Boolean) }
      def public_repository?(candidate)
        return false unless candidate.provider == "github" && candidate.hostname == "github.com"

        public_repositories.fetch(candidate.repo.downcase) do |repo|
          public_repositories[repo] = fetch_public_repository?(candidate)
        end
      end

      sig { returns(T::Hash[String, T::Boolean]) }
      def public_repositories
        @public_repositories ||= T.let({}, T.nilable(T::Hash[String, T::Boolean]))
      end

      sig { params(candidate: Dependabot::Source).returns(T::Boolean) }
      def fetch_public_repository?(candidate)
        Dependabot::Clients::GithubWithRetries
          .for_source(source: candidate, credentials: credentials)
          .public_repository?(candidate.repo)
      rescue Octokit::Error, Faraday::Error, JSON::ParserError
        false
      end

      sig { returns(T::Boolean) }
      def reliable_source_directory?
        MetadataFinders::Base::PACKAGE_MANAGERS_WITH_RELIABLE_DIRECTORIES
          .include?(dependency.package_manager)
      end
    end
  end
end
