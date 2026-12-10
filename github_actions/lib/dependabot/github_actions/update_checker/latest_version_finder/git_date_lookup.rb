# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "time"

require "dependabot/github_actions/repository_cloner"
require "dependabot/package/package_latest_version_finder"
require "dependabot/shared_helpers"
require "dependabot/source"
require "dependabot/update_checkers/base"

module Dependabot
  module GithubActions
    class UpdateChecker < Dependabot::UpdateCheckers::Base
      class LatestVersionFinder < Dependabot::Package::PackageLatestVersionFinder
        module GitDateLookup
          extend T::Helpers
          extend T::Sig

          requires_ancestor { Dependabot::GithubActions::UpdateChecker::LatestVersionFinder }

          sig do
            params(
              url: T.nilable(String),
              tag_name: T.nilable(String),
              commit_ref: String,
              repository_path: T.nilable(String)
            ).returns(T.nilable(String))
          end
          def self.fetch_date_from_git(url:, tag_name:, commit_ref:, repository_path: nil)
            source = T.must(Source.from_url(url))
            return fetch_date_from_repository(repository_path, tag_name, commit_ref) if repository_path

            SharedHelpers.in_a_temporary_directory(File.dirname(source.repo)) do |temp_dir|
              repo_contents_path = File.join(temp_dir, File.basename(source.repo))
              RepositoryCloner.clone(url: T.must(url), path: repo_contents_path, bare: true)
              fetch_date_from_repository(repo_contents_path, tag_name, commit_ref)
            end
          end

          sig do
            params(repo_contents_path: String, tag_name: T.nilable(String), commit_ref: String)
              .returns(T.nilable(String))
          end
          def self.fetch_date_from_repository(repo_contents_path, tag_name, commit_ref)
            Dir.chdir(repo_contents_path) do
              tag_date = if tag_name
                           SharedHelpers.run_shell_command(
                             "git for-each-ref --format=\"%(creatordate:iso)\" " \
                             "\"refs/tags/#{tag_name}\"",
                             fingerprint: "git for-each-ref --format=\"%(creatordate:iso)\" \"refs/tags/<tag_name>\""
                           ).strip
                         end
              date = tag_date if tag_date && !tag_date.empty?
              # --no-mailmap avoids reading .mailmap from a partial clone.
              date ||= SharedHelpers.run_shell_command(
                "git log -1 --no-mailmap --format=\"%cd\" --date=iso #{commit_ref}",
                fingerprint: "git log -1 --no-mailmap --format=\"%cd\" --date=iso <commit_ref>"
              ).strip

              Dependabot.logger.info("Found release date : #{Time.parse(date)}")
              date
            end
          end

          sig { params(commit: String, repository_path: T.nilable(String)).returns(T::Boolean) }
          def branch_commit_in_cooldown?(commit, repository_path: nil)
            return false unless cooldown_options&.included?(dependency.name)

            cooldowns = branch_commit_cooldowns
            return cooldowns.fetch(commit) if cooldowns.key?(commit)

            date = if repository_path
                     fetch_date_from_git(nil, commit_sha: commit, repository_path: repository_path)
                   else
                     fetch_date_from_git(nil, commit_sha: commit)
                   end
            cooldowns[commit] = check_if_version_in_cooldown_period?(date)
          rescue StandardError => e
            Dependabot.logger.warn(
              "Error (github actions) while checking release date for #{dependency.name}: #{e.message}"
            )
            branch_commit_cooldowns[commit] = false
          end

          sig { params(commit: String).returns(T::Boolean) }
          def branch_commit_cooldown_cached?(commit)
            branch_commit_cooldowns.key?(commit)
          end
        end
      end
    end
  end
end
