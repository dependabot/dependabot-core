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
            suggested_changelog_url: suggested_changelog_url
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
            suggested_changelog_url: suggested_changelog_url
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
            suggested_changelog_url: suggested_changelog_url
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
            suggested_changelog_url: suggested_changelog_url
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

      # Whether the source was chosen by package metadata (e.g. a registry's
      # repository field), which the package publisher controls rather than
      # the repository being updated.
      sig { overridable.returns(T::Boolean) }
      def source_from_package_metadata?
        false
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
