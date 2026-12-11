# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/clients/github_release"
require "dependabot/clients/github_with_retries"
require "dependabot/credential"
require "dependabot/logger"
require "dependabot/source"

module Dependabot
  # Fetches the GitHub Releases for a git source once and answers lookups
  # against them. Non-GitHub sources and fetch errors yield no releases, and
  # every result (including an empty one) is cached for the instance lifetime.
  class GithubReleasesLookup
    extend T::Sig

    sig { params(source_url: T.nilable(String), credentials: T::Array[Dependabot::Credential]).void }
    def initialize(source_url:, credentials:)
      @source_url = source_url
      @credentials = credentials
    end

    sig { returns(T::Array[Dependabot::Clients::GithubRelease]) }
    def releases
      @releases ||= T.let(fetch_releases, T.nilable(T::Array[Dependabot::Clients::GithubRelease]))
    end

    sig { params(tag_name: String).returns(T.nilable(Dependabot::Clients::GithubRelease)) }
    def find_by_tag(tag_name)
      releases.find { |release| release.tag_name == tag_name }
    end

    private

    sig { returns(T.nilable(String)) }
    attr_reader :source_url

    sig { returns(T::Array[Dependabot::Credential]) }
    attr_reader :credentials

    sig { returns(T::Array[Dependabot::Clients::GithubRelease]) }
    def fetch_releases
      source = Source.from_url(source_url)
      return [] unless source&.provider == "github"

      github_source = T.must(source)
      client = Dependabot::Clients::GithubWithRetries.for_source(source: github_source, credentials: credentials)
      releases = T.let(
        client.releases(github_source.repo, per_page: 100),
        T.nilable(T::Array[Sawyer::Resource])
      )
      (releases || []).filter_map do |release|
        Dependabot::Clients::GithubRelease.from_resource(release)
      end
    rescue StandardError => e
      Dependabot.logger.debug("Error fetching GitHub releases: #{e.message}")
      []
    end
  end
end
