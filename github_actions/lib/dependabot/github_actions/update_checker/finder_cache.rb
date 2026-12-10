# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/github_actions/repository_cloner"
require "dependabot/shared_helpers"

module Dependabot
  module GithubActions
    class UpdateChecker < Dependabot::UpdateCheckers::Base
      module FinderCache
        extend T::Helpers
        extend T::Sig

        requires_ancestor { Dependabot::GithubActions::UpdateChecker }

        private

        sig do
          params(
            block: T.proc.returns(T::Array[Dependabot::DependencyRequirement])
          ).returns(T::Array[Dependabot::DependencyRequirement])
        end
        def with_branch_commit_cooldown_repository_cache(&block)
          return yield unless dependency.requirements.length > 1 && update_cooldown&.included?(dependency.name)

          SharedHelpers.in_a_temporary_directory do |directory|
            @branch_commit_cooldown_temp_dir = T.let(directory.to_s, T.nilable(String))
            @branch_commit_cooldown_repository_paths = T.let({}, T.nilable(T::Hash[String, String]))
            begin
              yield
            ensure
              @branch_commit_cooldown_temp_dir = nil
              @branch_commit_cooldown_repository_paths = nil
            end
          end
        end

        sig { params(source: GitSource, ref: String, commit: String).returns(String) }
        def branch_commit_after_cooldown(source, ref, commit)
          return commit unless update_cooldown&.included?(dependency.name)

          @branch_commit_cooldowns ||= T.let({}, T.nilable(T::Hash[T::Array[T.nilable(String)], T::Boolean]))
          key = [source.fetch(:url, nil), commit]
          in_cooldown = @branch_commit_cooldowns.fetch(key) do
            finder = branch_commit_cooldown_finder(source)
            repository_path = branch_commit_cooldown_repository_path(source)
            @branch_commit_cooldowns[key] = if repository_path
                                              finder.branch_commit_in_cooldown?(
                                                commit,
                                                repository_path: repository_path
                                              )
                                            else
                                              finder.branch_commit_in_cooldown?(commit)
                                            end
          end
          in_cooldown ? ref : commit
        end

        sig { params(source: GitSource).returns(Dependabot::GithubActions::UpdateChecker::LatestVersionFinder) }
        def branch_commit_cooldown_finder(source)
          url = T.must(source.fetch(:url, nil))
          @branch_commit_cooldown_finders ||= T.let(
            {},
            T.nilable(T::Hash[String, Dependabot::GithubActions::UpdateChecker::LatestVersionFinder])
          )
          @branch_commit_cooldown_finders[url] ||=
            build_latest_version_finder(per_source_dependency(source, nil))
        end

        sig { params(source: GitSource).returns(T.nilable(String)) }
        def branch_commit_cooldown_repository_path(source)
          directory = @branch_commit_cooldown_temp_dir
          return unless directory

          url = T.must(source.fetch(:url, nil))
          @branch_commit_cooldown_repository_paths ||= T.let(
            {},
            T.nilable(T::Hash[String, String])
          )
          return @branch_commit_cooldown_repository_paths[url] if @branch_commit_cooldown_repository_paths.key?(url)

          path = File.join(directory, "repository-#{@branch_commit_cooldown_repository_paths.length}")
          Dependabot::GithubActions::RepositoryCloner.clone(url: url, path: path, bare: true)
          @branch_commit_cooldown_repository_paths[url] = path
        end

        sig do
          params(
            git_source: Dependabot::GithubActions::UpdateChecker::GitSource,
            floor: String
          ).returns(Dependabot::GithubActions::UpdateChecker::LatestVersionFinder)
        end
        def ref_security_fix_finder(git_source, floor)
          url = git_source.fetch(:url, nil)
          return build_latest_version_finder(per_source_dependency(git_source, floor)) unless url

          normalized_floor = if version_class.correct?(floor)
                               version_class.new(floor).to_s
                             else
                               floor
                             end
          key = [url, normalized_floor]
          @ref_security_fix_finders ||= T.let(
            {},
            T.nilable(T::Hash[T::Array[String], Dependabot::GithubActions::UpdateChecker::LatestVersionFinder])
          )
          @ref_security_fix_finders[key] ||=
            build_latest_version_finder(per_source_dependency(git_source, normalized_floor))
        end
      end
    end
  end
end
