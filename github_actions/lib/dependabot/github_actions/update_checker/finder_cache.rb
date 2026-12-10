# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/github_actions/containing_branch_finder"
require "dependabot/github_actions/repository_cloner"
require "dependabot/shared_helpers"
require "dependabot/source"
require "dependabot/update_checkers/base"

module Dependabot
  module GithubActions
    class UpdateChecker < Dependabot::UpdateCheckers::Base
      module FinderCache
        extend T::Helpers
        extend T::Sig

        requires_ancestor { Dependabot::GithubActions::UpdateChecker }

        private

        sig { params(source_checker: Dependabot::GitCommitChecker).returns(T.nilable(String)) }
        def latest_commit_for_pinned_ref(source_checker)
          source_details = source_checker.dependency_source_details
          cache_key = [source_details&.url, source_details&.ref]
          @latest_commit_for_pinned_ref ||= T.let(
            {},
            T.nilable(T::Hash[T::Array[T.nilable(String)], T.nilable(String)])
          )
          cache = @latest_commit_for_pinned_ref
          return cache.fetch(cache_key) if cache.key?(cache_key)

          cache[cache_key] = T.let(
            begin
              head_commit_for_ref_sha = source_checker.head_commit_for_pinned_ref
              if head_commit_for_ref_sha
                head_commit_for_ref_sha
              else
                url = source_details&.url
                path = branch_repository_path({ url: T.must(url) })
                if path
                  branch_head_in_repository(path, source_checker)
                else
                  repository = T.must(Source.from_url(url))
                  SharedHelpers.in_a_temporary_directory(File.dirname(repository.repo)) do |temp_dir|
                    repo_contents_path = File.join(temp_dir, File.basename(repository.repo))
                    RepositoryCloner.clone(url: T.must(url), path: repo_contents_path)
                    branch_head_in_repository(repo_contents_path, source_checker)
                  end
                end
              end
            end,
            T.nilable(String)
          )
        end

        sig { params(path: String, source_url: String).void }
        def cache_branch_heads_in_repository(path, source_url)
          return unless dependency.requirements.length > 1

          @latest_commit_for_pinned_ref ||= T.let(
            {},
            T.nilable(T::Hash[T::Array[T.nilable(String)], T.nilable(String)])
          )
          cache = @latest_commit_for_pinned_ref
          dependency.requirements.each do |requirement|
            source = git_source_for(requirement.source_hash)
            next unless source && source[:url] == source_url

            cache_branch_head_in_repository(path, source_url, source, cache)
          end
        end

        sig do
          params(
            path: String,
            source_url: String,
            source: GitSource,
            cache: T::Hash[T::Array[T.nilable(String)], T.nilable(String)]
          ).void
        end
        def cache_branch_head_in_repository(path, source_url, source, cache)
          ref = source[:ref]
          return unless ref

          cache_key = [source_url, ref]
          return if cache.key?(cache_key)

          source_checker = git_helper.git_commit_checker_for(source)
          return unless source_checker.pinned_ref_looks_like_commit_sha?
          return if source_checker.local_tag_for_pinned_sha

          head_commit_for_ref_sha = source_checker.head_commit_for_pinned_ref
          if head_commit_for_ref_sha
            cache[cache_key] = head_commit_for_ref_sha
            return
          end

          cache[cache_key] = T.let(
            Dir.chdir(path) do
              branch = ContainingBranchFinder.find(ref)
              source_checker.head_commit_for_local_branch(branch) if branch
            end,
            T.nilable(String)
          )
        end

        sig { params(path: String, source_checker: Dependabot::GitCommitChecker).returns(T.nilable(String)) }
        def branch_head_in_repository(path, source_checker)
          Dir.chdir(path) do
            ref_branch = ContainingBranchFinder.find(T.must(source_checker.dependency_source_details&.ref))
            source_checker.head_commit_for_local_branch(ref_branch) if ref_branch
          end
        end

        sig do
          params(
            block: T.proc.returns(T::Array[Dependabot::DependencyRequirement])
          ).returns(T::Array[Dependabot::DependencyRequirement])
        end
        def with_branch_repository_cache(&block)
          return yield unless dependency.requirements.length > 1

          SharedHelpers.in_a_temporary_directory do |directory|
            @branch_repository_temp_dir = T.let(directory.to_s, T.nilable(String))
            @branch_repository_paths = T.let({}, T.nilable(T::Hash[String, String]))
            begin
              yield
            ensure
              @branch_repository_temp_dir = nil
              @branch_repository_paths = nil
            end
          end
        end

        sig { params(source: GitSource, ref: String, commit: String).returns(String) }
        def branch_commit_after_cooldown(source, ref, commit)
          return commit unless update_cooldown&.included?(dependency.name)

          url = T.must(source.fetch(:url, nil))
          @branch_commit_cooldown_unavailable_urls ||= T.let(
            {},
            T.nilable(T::Hash[String, T::Boolean])
          )
          return commit if @branch_commit_cooldown_unavailable_urls[url]

          @branch_commit_cooldowns ||= T.let({}, T.nilable(T::Hash[T::Array[T.nilable(String)], T::Boolean]))
          key = [url, commit]
          in_cooldown = @branch_commit_cooldowns.fetch(key) do
            @branch_commit_cooldowns[key] = branch_commit_in_cooldown_for(source, url, commit)
          end
          in_cooldown ? ref : commit
        end

        sig { params(source: GitSource, url: String, commit: String).returns(T::Boolean) }
        def branch_commit_in_cooldown_for(source, url, commit)
          finder = branch_commit_cooldown_finder(source)
          repository_path = if finder.branch_commit_cooldown_cached?(commit)
                              nil
                            else
                              branch_repository_path(source)
                            end
          finder.branch_commit_in_cooldown?(commit, repository_path: repository_path)
        rescue StandardError => e
          T.must(@branch_commit_cooldown_unavailable_urls)[url] = true
          Dependabot.logger.warn(
            "Error (github actions) while checking release date for #{dependency.name}: #{e.message}"
          )
          false
        end

        sig { params(source: GitSource).returns(Dependabot::GithubActions::UpdateChecker::LatestVersionFinder) }
        def branch_commit_cooldown_finder(source)
          url = T.must(source.fetch(:url, nil))
          @branch_commit_cooldown_finders ||= T.let(
            {},
            T.nilable(T::Hash[String, Dependabot::GithubActions::UpdateChecker::LatestVersionFinder])
          )
          @branch_commit_cooldown_finders[url] ||=
            if primary_requirement_matches_source?(source)
              T.must(latest_version_finder)
            else
              build_latest_version_finder(per_source_dependency(source, nil))
            end
        end

        sig { params(source: GitSource).returns(T::Boolean) }
        def primary_requirement_matches_source?(source)
          requirement = dependency.requirements.first
          return false unless requirement

          requirement.source_string("url") == source.fetch(:url, nil) &&
            requirement.source_string("ref") == source.fetch(:ref, nil)
        end

        sig { params(source: GitSource).returns(T.nilable(String)) }
        def branch_repository_path(source)
          directory = @branch_repository_temp_dir
          return unless directory

          url = T.must(source.fetch(:url, nil))
          @branch_repository_paths ||= T.let(
            {},
            T.nilable(T::Hash[String, String])
          )
          return @branch_repository_paths[url] if @branch_repository_paths.key?(url)

          path = File.join(directory, "repository-#{@branch_repository_paths.length}")
          Dependabot::GithubActions::RepositoryCloner.clone(url: url, path: path)
          @branch_repository_paths[url] = path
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
          key = [url, normalized_floor, git_source.fetch(:ref, "")]
          @ref_security_fix_finders ||= T.let(
            {},
            T.nilable(T::Hash[T::Array[String], Dependabot::GithubActions::UpdateChecker::LatestVersionFinder])
          )
          @ref_security_fix_finders[key] ||=
            build_latest_version_finder(per_source_dependency(git_source, normalized_floor))
        end

        sig do
          params(
            git_source: T.nilable(GitSource),
            ref: String,
            version: T.nilable(Dependabot::Version)
          ).void
        end
        def remember_selected_release_version(git_source, ref, version)
          url = git_source&.fetch(:url, nil)
          source_ref = git_source&.fetch(:ref, nil)
          return unless url && source_ref && version && ref.match?(/\A[0-9a-f]{40}\z/i)

          @selected_release_versions ||= T.let(
            {},
            T.nilable(T::Hash[T::Array[String], Dependabot::Version])
          )
          @selected_release_versions[[url, ref, source_ref]] = version
        end

        sig do
          params(git_source: GitSource, ref: String, source_ref: String)
            .returns(T.nilable(Dependabot::Version))
        end
        def selected_release_version(git_source, ref, source_ref:)
          return unless ref.match?(/\A[0-9a-f]{40}\z/i)

          url = git_source.fetch(:url, nil)
          return unless url

          @selected_release_versions ||= T.let(
            {},
            T.nilable(T::Hash[T::Array[String], Dependabot::Version])
          )
          return @selected_release_versions[[url, ref, source_ref]] if
            @selected_release_versions.key?([url, ref, source_ref])

          matching_versions = @selected_release_versions.filter_map do |key, version|
            candidate_url, candidate_ref = key
            version if candidate_url == url && candidate_ref == ref
          end.uniq
          matching_versions.one? ? matching_versions.first : nil
        end

        sig { params(requirement: Dependabot::DependencyRequirement).returns(String) }
        def source_ref_for_requirement(requirement)
          declaration = requirement.metadata_string("declaration_string")
          return T.must(requirement.source_string("ref")) unless declaration

          T.must(declaration.split("@").last)
        end
      end
    end
  end
end
