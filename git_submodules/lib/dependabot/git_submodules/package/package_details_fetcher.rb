# typed: strong
# frozen_string_literal: true

require "json"
require "time"
require "excon"
require "nokogiri"
require "sorbet-runtime"
require "dependabot/registry_client"
require "dependabot/git_submodules"
require "dependabot/package/package_release"
require "dependabot/package/package_details"

module Dependabot
  module GitSubmodules
    module Package
      class PackageDetailsFetcher
        extend T::Sig

        sig do
          params(
            dependency: Dependabot::Dependency,
            credentials: T::Array[Dependabot::Credential]
          ).void
        end
        def initialize(dependency:, credentials:)
          @dependency = dependency
          @credentials = credentials

          @url = T.let(url, String)
        end

        sig { returns(Dependabot::Dependency) }
        attr_reader :dependency

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig { returns(T.nilable(T::Array[Dependabot::Package::PackageRelease])) }
        def available_versions
          sha_to_tags = build_sha_to_tags
          versions_metadata = T.let(fetch_tags_and_release_date, T.nilable(T::Array[GitTagWithDetail]))

          # we fallback to the git based tag info if no versions metadata is available
          if versions_metadata && versions_metadata.empty?
            versions_metadata = T.let(
              fetch_latest_tag_info,
              T.nilable(T::Array[GitTagWithDetail])
            )
          end

          # as git submodules do not have versions (refs/tags are used instead), we use a pseudo version as placeholder
          pseudo_version = T.must(versions_metadata).length + 1

          T.must(versions_metadata).flat_map do |version_details|
            process_metadata(version_details, sha_to_tags, pseudo_version -= 1)
          end
        end

        private

        ObjectHash = T.type_alias { T::Hash[String, Object] }
        private_constant :ObjectHash

        sig { returns(T::Array[GitTagWithDetail]) }
        def fetch_latest_tag_info
          parsed_results = T.let([], T::Array[GitTagWithDetail])

          git_commit_checker = build_client

          parsed_results <<
            GitTagWithDetail.new(
              tag: T.must(git_commit_checker.head_commit_for_current_branch)
            )

          parsed_results
        end

        TARGET_COMMITS_TO_FETCH = 500
        private_constant :TARGET_COMMITS_TO_FETCH

        sig { returns(T::Array[GitTagWithDetail]) }
        def fetch_tags_and_release_date
          parsed_results = T.let([], T::Array[GitTagWithDetail])

          begin
            Dependabot.logger.info("Fetching release info for Git Submodules: #{dependency.name}")
            client = build_client

            sha = T.let(nil, T.nilable(String))
            catch :found do
              while parsed_results.length < TARGET_COMMITS_TO_FETCH
                max_len = Dependabot::GitMetadataFetcher::MAX_COMMITS_PER_PAGE
                max_len -= 1 unless sha.nil?
                count = each_commit(client, sha) do |commit|
                  sha = commit.tag
                  parsed_results << commit
                  throw :found if sha == dependency.version
                end
                break if count < max_len
              end
            end
            parsed_results
          rescue StandardError => e
            Dependabot.logger.error("Error while fetching package info for git submodule: #{e.message}")
            parsed_results
          end
        end

        sig { returns(Dependabot::GitCommitChecker) }
        def build_client
          Dependabot::GitCommitChecker.new(
            dependency: dependency,
            credentials: credentials
          )
        end

        sig { returns(String) }
        def url
          T.must(dependency.source_string("url"))
        end

        sig { returns(T::Hash[String, T::Array[String]]) }
        def build_sha_to_tags
          build_client.tags.each_with_object(T.let({}, T::Hash[String, T::Array[String]])) do |tag, sha_to_tags|
            (sha_to_tags[tag.commit_sha] ||= []) << tag.name
          end
        end

        sig do
          params(
            client: Dependabot::GitCommitChecker,
            sha: T.nilable(String),
            _block: T.proc.params(commit: GitTagWithDetail).void
          ).returns(Integer)
        end
        def each_commit(client, sha, &_block)
          response = sha.nil? ? client.ref_details_for_pinned_ref : client.ref_details(sha)

          unless response.status == 200
            Dependabot.logger.error(
              "Error while fetching details for #{dependency.name} " \
              "Detail : #{response.body}"
            )
          end

          return 0 unless response.status == 200

          values = T.cast(JSON.parse(response.body), Object)
          raise TypeError, "Git submodule commit response must be an array" unless values.is_a?(Array)

          offset = sha.nil? ? 0 : 1
          commits = values.drop(offset)
          commits.each_with_index do |entry, index|
            yield commit_details(T.cast(entry, Object), index + offset)
          end
          commits.length
        end

        sig { params(value: Object, index: Integer).returns(GitTagWithDetail) }
        def commit_details(value, index)
          context = "Git submodule commits[#{index}]"
          fields = object_hash(value, context)
          details = object_hash(fields["commit"], "#{context}.commit")
          committer = object_hash(details["committer"], "#{context}.commit.committer")
          date = committer["date"]

          GitTagWithDetail.new(
            tag: string_value(fields["sha"], "#{context}.sha"),
            release_date: date.nil? ? nil : string_value(date, "#{context}.commit.committer.date")
          )
        end

        sig { params(value: Object, context: String).returns(ObjectHash) }
        def object_hash(value, context)
          raise TypeError, "#{context} must be an object" unless value.is_a?(Hash)

          value.to_h do |raw_key, raw_value|
            key = T.cast(raw_key, Object)
            raise TypeError, "#{context} keys must be strings" unless key.is_a?(String)

            [key, T.cast(raw_value, Object)]
          end
        end

        sig { params(value: Object, context: String).returns(String) }
        def string_value(value, context)
          return value if value.is_a?(String)

          raise TypeError, "#{context} must be a string"
        end

        sig do
          params(
            version_details: GitTagWithDetail,
            sha_to_tags: T::Hash[String, T::Array[String]],
            pseudo_version: Integer
          ).returns(T::Array[Dependabot::Package::PackageRelease])
        end
        def process_metadata(version_details, sha_to_tags, pseudo_version)
          released_at = version_details.release_date ? Time.parse(T.must(version_details.release_date)) : nil
          sha = version_details.tag

          normalized_versions(sha, sha_to_tags, pseudo_version).map do |version|
            Dependabot::Package::PackageRelease.new(
              version: version,
              tag: sha,
              released_at: released_at
            )
          end
        end

        sig do
          params(
            sha: String,
            sha_to_tags: T::Hash[String, T::Array[String]],
            pseudo_version: Integer
          ).returns(T::Array[Dependabot::Version])
        end
        def normalized_versions(sha, sha_to_tags, pseudo_version)
          versions = Array(sha_to_tags[sha]).map do |tag_name|
            normalized_version(tag_name, pseudo_version)
          end

          versions << normalized_version(sha, pseudo_version)

          versions.uniq
        end

        sig { params(tag: String, pseudo_version: Integer).returns(Dependabot::Version) }
        def normalized_version(tag, pseudo_version)
          if Dependabot::Version.valid_semver?(tag)
            Dependabot::Version.new(tag)
          elsif tag.start_with?("v") && GitSubmodules::Version.valid_semver?(T.must(tag[1..]))
            Dependabot::Version.new(tag[1..])
          elsif tag.match?(/\An\d+(?:\.\d+){3}\z/)
            # nv-codec-headers uses four-part tags prefixed with "n".
            Dependabot::Version.new(tag.delete_prefix("n"))
          else
            Dependabot::Version.new("0.0.0-0.#{pseudo_version}")
          end
        end
      end
    end
  end
end
