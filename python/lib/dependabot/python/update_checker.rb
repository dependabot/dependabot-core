# typed: strict
# frozen_string_literal: true

require "excon"
require "json"
require "sorbet-runtime"

require "dependabot/dependency"
require "dependabot/dependency_requirement"
require "dependabot/errors"
require "dependabot/python/file_parser"
require "dependabot/python/file_updater/requirement_file_updater"
require "dependabot/python/name_normaliser"
require "dependabot/python/requirement_parser"
require "dependabot/python/requirement"
require "dependabot/registry_client"
require "dependabot/requirements_update_strategy"
require "dependabot/update_checkers"
require "dependabot/update_checkers/base"

module Dependabot
  module Python
    # rubocop:disable-next Metrics/ClassLength
    class UpdateChecker < Dependabot::UpdateCheckers::Base
      extend T::Sig

      require_relative "update_checker/poetry_version_resolver"
      require_relative "update_checker/pipenv_version_resolver"
      require_relative "update_checker/pip_compile_version_resolver"
      require_relative "update_checker/pip_version_resolver"
      require_relative "update_checker/requirements_updater"
      require_relative "update_checker/latest_version_finder"

      PyprojectDocument = FileParser::PyprojectDocument

      MAIN_PYPI_INDEXES = %w(
        https://pypi.python.org/simple/
        https://pypi.org/simple/
      ).freeze
      VERSION_REGEX = /[0-9]+(?:\.[A-Za-z0-9\-_]+)*/

      sig { override.returns(T.nilable(Gem::Version)) }
      def latest_version
        return latest_version_for_git_dependency if git_dependency?

        @latest_version ||= T.let(
          fetch_latest_version,
          T.nilable(Gem::Version)
        )
      end

      sig { override.returns(T.nilable(Gem::Version)) }
      def latest_resolvable_version
        return latest_resolvable_version_for_git_dependency if git_dependency?

        @latest_resolvable_version ||= T.let(
          if resolver_type == :requirements
            resolver.latest_resolvable_version
          elsif resolver_type == :pip_compile && resolver.resolvable?(version: latest_version)
            latest_version
          else
            resolver.latest_resolvable_version(
              requirement: unlocked_requirement_string
            )
          end,
          T.nilable(Gem::Version)
        )
      end

      sig { override.returns(T.nilable(Gem::Version)) }
      def latest_resolvable_version_with_no_unlock
        return T.cast(dependency.version, T.nilable(Gem::Version)) if git_dependency? && git_commit_checker.pinned?

        @latest_resolvable_version_with_no_unlock ||= T.let(
          if resolver_type == :requirements
            resolver.latest_resolvable_version_with_no_unlock
          elsif resolver_type == :poetry
            resolver.latest_resolvable_version(requirement: nil)
          else
            resolver.latest_resolvable_version(
              requirement: current_requirement_string
            )
          end,
          T.nilable(Gem::Version)
        )
      end

      sig { override.returns(T.nilable(Gem::Version)) }
      def lowest_security_fix_version
        # A git dependency's version is whatever the lockfile records for that package, not a commit
        # sha, so `existing_version_is_sha?` does not exclude it from security updates the way it does
        # elsewhere. Its index has no bearing on the pinned ref: answering with a version from there
        # would title the pull request with a fix the diff does not apply.
        return nil if git_dependency?

        latest_version_finder.lowest_security_fix_version
      end

      sig { override.returns(T.nilable(Gem::Version)) }
      def lowest_resolvable_security_fix_version
        raise "Dependency not vulnerable!" unless vulnerable?

        @lowest_resolvable_security_fix_version ||= T.let(
          fetch_lowest_resolvable_security_fix_version,
          T.nilable(Gem::Version)
        )
      end

      sig { override.returns(T::Array[Dependabot::DependencyRequirement]) }
      def updated_requirements
        return updated_git_requirements if git_dependency?

        requirements_at_version(dependency, preferred_resolvable_version&.to_s)
      end

      sig { override.returns(T::Boolean) }
      def requirements_unlocked_or_can_be?
        !requirements_update_strategy.lockfile_only?
      end

      sig { override.returns(Dependabot::RequirementsUpdateStrategy) }
      def requirements_update_strategy
        # If passed in as an option (in the base class) honour that option
        return @requirements_update_strategy if @requirements_update_strategy

        # Otherwise, check if this is a library or not
        library? ? RequirementsUpdateStrategy::WidenRanges : RequirementsUpdateStrategy::BumpVersions
      end

      private

      sig do
        params(dep: Dependabot::Dependency, version: T.nilable(String)).returns(T::Array[Dependabot::DependencyRequirement])
      end
      def requirements_at_version(dep, version)
        RequirementsUpdater.new(
          requirements: dep.requirements,
          latest_resolvable_version: version,
          update_strategy: requirements_update_strategy,
          has_lockfile: !(pipfile_lock || poetry_lock).nil?
        ).updated_requirements
      end

      sig { returns(T::Boolean) }
      def git_dependency?
        git_commit_checker.git_dependency?
      end

      sig { returns(T.nilable(Gem::Version)) }
      def latest_version_for_git_dependency
        latest_git_version_details&.version
      end

      sig { returns(T.nilable(Gem::Version)) }
      def latest_resolvable_version_for_git_dependency
        # For git dependencies, we assume the latest version is resolvable
        latest_version_for_git_dependency
      end

      sig { returns(T::Array[Dependabot::DependencyRequirement]) }
      def updated_git_requirements
        updated_source = updated_git_source
        return dependency.requirements unless updated_source

        dependency.requirements.map do |req|
          Dependabot::DependencyRequirement.create(req.merge(source: updated_source))
        end
      end

      sig { returns(T.nilable(T::Hash[Symbol, T.untyped])) }
      def updated_git_source
        # Update the git tag if a new version is available
        if git_commit_checker.pinned_ref_looks_like_version? && latest_git_version_details
          new_tag = T.must(latest_git_version_details).tag
          source_details = dependency.source_details
          return source_details.transform_keys(&:to_sym).merge(ref: new_tag) if source_details
        end

        # Otherwise return the original source
        dependency.source_details&.transform_keys(&:to_sym)
      end

      sig { returns(T.nilable(Dependabot::GitTagDetails)) }
      def latest_git_version_details
        @latest_git_version_details ||= T.let(
          git_commit_checker.local_tag_for_latest_version(@update_cooldown),
          T.nilable(Dependabot::GitTagDetails)
        )
      end

      sig { returns(Dependabot::GitCommitChecker) }
      def git_commit_checker
        @git_commit_checker ||= T.let(
          Dependabot::GitCommitChecker.new(
            dependency: dependency,
            credentials: credentials
          ),
          T.nilable(Dependabot::GitCommitChecker)
        )
      end

      sig { override.returns(T::Boolean) }
      def latest_version_resolvable_with_full_unlock?
        coupled_pin_updates.any?
      end

      sig { override.returns(T::Array[Dependabot::Dependency]) }
      def updated_dependencies_after_full_unlock
        coupled_pin_updates
      end

      sig { returns(T::Array[Dependabot::Dependency]) }
      def coupled_pin_updates
        @coupled_pin_updates ||= T.let(resolve_coupled_pin_updates, T.nilable(T::Array[Dependabot::Dependency]))
      end

      sig { returns(T::Array[Dependabot::Dependency]) }
      def resolve_coupled_pin_updates
        return [] unless dependency.package_manager == "pip" && dependency_group && resolver_type == :requirements
        # The updater passes this policy where a companion update can be grouped with this one
        return [] unless options[:companion_update_policy]

        plan = pip_version_resolver.coupled_pins(security: vulnerable?)
        return [] unless plan

        candidate, (name, version) = plan
        peer = constraint_peers.find { |dep| dep.name == name }
        return [] unless peer && eligible_companion?(peer, version)

        coupled_updates_for(candidate, peer, version)
      end

      # The dependencies in these files, parsed only once a coupled pin is planned
      sig { returns(T::Array[Dependabot::Dependency]) }
      def constraint_peers
        @constraint_peers ||= T.let(
          Python::FileParser.new(dependency_files: dependency_files, source: nil, credentials: credentials).parse,
          T.nilable(T::Array[Dependabot::Dependency])
        )
      end

      sig { params(candidate: String, peer: Dependabot::Dependency, version: String).returns(T::Array[Dependabot::Dependency]) }
      def coupled_updates_for(candidate, peer, version)
        lead_update = pin_update(dependency, candidate)
        companion_update = pin_update(peer, version)
        return [] unless lead_update && companion_update

        updates = [lead_update, companion_update]
        return [] unless pip_version_resolver.compatible_coupled_updates?(updates, updated_pyprojects(updates))

        companion_update.metadata[:companion_update] = true
        updates
      end

      sig { params(updates: T::Array[Dependabot::Dependency]).returns(T::Array[Dependabot::DependencyFile]) }
      def updated_pyprojects(updates)
        files = dependency_files.select { |file| File.basename(file.name) == "pyproject.toml" }
        return [] if files.empty?

        names = files.map(&:name)
        projected = updates.map { |update| pyproject_update(update, names) }
        FileUpdater::RequirementFileUpdater.new(
          dependencies: projected,
          dependency_files: files,
          credentials: credentials
        ).updated_dependency_files
      end

      sig { params(update: Dependabot::Dependency, files: T::Array[String]).returns(Dependabot::Dependency) }
      def pyproject_update(update, files)
        Dependabot::Dependency.new(
          name: update.name,
          requirements: update.requirements.select { |req| files.include?(req.file) },
          previous_requirements: update.previous_requirements&.select { |req| files.include?(req.file) },
          package_manager: update.package_manager
        )
      end

      sig { params(peer: Dependabot::Dependency, version: String).returns(T::Boolean) }
      def eligible_companion?(peer, version)
        current = peer.numeric_version
        return false unless current && Python::Version.new(version) > current

        policy = T.cast(
          options.fetch(:companion_update_policy),
          T.proc.params(peer: Dependabot::Dependency).returns([T::Array[String], T::Array[Dependabot::SecurityAdvisory]])
        )
        ignored, advisories = policy.call(peer)
        PipVersionResolver.new(
          dependency: peer,
          dependency_files: dependency_files,
          credentials: credentials,
          ignored_versions: ignored,
          security_advisories: advisories,
          update_cooldown: @update_cooldown
        ).eligible_pin_version?(version)
      end

      sig { params(dep: Dependabot::Dependency, version: String).returns(T.nilable(Dependabot::Dependency)) }
      def pin_update(dep, version)
        updated = requirements_at_version(dep, version)
        return if updated == dep.requirements || updated.any? { |req| req.requirement == :unfixable }

        Dependabot::Dependency.new(
          name: dep.name,
          version: version,
          requirements: updated,
          previous_version: dep.version,
          previous_requirements: dep.requirements,
          package_manager: dep.package_manager,
          directory: dep.directory,
          metadata: dep.metadata.dup
        )
      end

      sig { returns(T.nilable(Gem::Version)) }
      def fetch_lowest_resolvable_security_fix_version
        fix_version = lowest_security_fix_version
        return latest_resolvable_version if fix_version.nil?

        return resolver.lowest_resolvable_security_fix_version if resolver_type == :requirements

        resolver.resolvable?(version: fix_version) ? fix_version : nil
      end

      sig { returns(T.untyped) }
      def resolver
        case resolver_type
        when :pip_compile then pip_compile_version_resolver
        when :pipenv then pipenv_version_resolver
        when :poetry then poetry_version_resolver
        when :requirements then pip_version_resolver
        else raise "Unexpected resolver type #{resolver_type}"
        end
      end

      sig { returns(Symbol) }
      def resolver_type
        reqs = requirements

        # If there are no requirements then this is a sub-dependency. It
        # must come from one of Pipenv, Poetry or pip-tools, and can't come
        # from the first two unless they have a lockfile.
        return subdependency_resolver if reqs.none?

        # Otherwise, this is a top-level dependency, and we can figure out
        # which resolver to use based on the filename of its requirements
        return :pipenv if updating_pipfile?
        return pyproject_resolver if updating_pyproject?
        return :pip_compile if updating_in_file?

        if dependency.version && !exact_requirement?(reqs)
          subdependency_resolver
        else
          :requirements
        end
      end

      sig { returns(Symbol) }
      def subdependency_resolver
        return :pipenv if pipfile_lock
        return :poetry if poetry_lock
        return :pip_compile if pip_compile_files.any?

        raise "Claimed to be a sub-dependency, but no lockfile exists!"
      end

      sig { returns(Symbol) }
      def pyproject_resolver
        # For hybrid projects with both [tool.poetry] and [project] sections but no lockfile,
        # use the requirements resolver to handle PEP 621 dependencies
        # For pure Poetry projects, use Poetry resolver even without lockfile
        return :poetry if poetry_based? && (poetry_lock || !pyproject_document.project?)

        :requirements
      end

      sig { params(reqs: T::Array[Dependabot::DependencyRequirement]).returns(T::Boolean) }
      def exact_requirement?(reqs)
        reqs = reqs.filter_map(&:requirement_string)
        reqs = reqs.flat_map { |r| r.split(",").map(&:strip) }
        reqs.any? { |r| Python::Requirement.new(r).exact? }
      end

      sig { returns(PipenvVersionResolver) }
      def pipenv_version_resolver
        @pipenv_version_resolver ||= T.let(
          PipenvVersionResolver.new(
            dependency: dependency,
            dependency_files: dependency_files,
            credentials: credentials,
            repo_contents_path: repo_contents_path
          ),
          T.nilable(PipenvVersionResolver)
        )
      end

      sig { overridable.returns(Object) }
      def pip_compile_version_resolver
        @pip_compile_version_resolver ||= T.let(
          PipCompileVersionResolver.new(
            dependency: dependency,
            dependency_files: dependency_files,
            credentials: credentials,
            repo_contents_path: repo_contents_path
          ),
          T.nilable(PipCompileVersionResolver)
        )
      end

      sig { returns(PoetryVersionResolver) }
      def poetry_version_resolver
        @poetry_version_resolver ||= T.let(
          PoetryVersionResolver.new(
            dependency: dependency,
            dependency_files: dependency_files,
            credentials: credentials,
            repo_contents_path: repo_contents_path
          ),
          T.nilable(PoetryVersionResolver)
        )
      end

      sig { returns(PipVersionResolver) }
      def pip_version_resolver
        @pip_version_resolver ||= T.let(
          PipVersionResolver.new(
            dependency: dependency,
            dependency_files: dependency_files,
            credentials: credentials,
            ignored_versions: ignored_versions,
            update_cooldown: @update_cooldown,
            raise_on_ignored: @raise_on_ignored,
            security_advisories: security_advisories,
            pin_metadata_cache: PipVersionResolver.job_pin_metadata_cache
          ),
          T.nilable(PipVersionResolver)
        )
      end

      sig { returns(T::Hash[Symbol, T.untyped]) }
      def resolver_args
        {
          dependency: dependency,
          dependency_files: dependency_files,
          credentials: credentials,
          repo_contents_path: repo_contents_path
        }
      end

      sig { returns(T.nilable(String)) }
      def current_requirement_string
        reqs = requirements
        return if reqs.none?

        requirement = reqs.find do |r|
          file = r.file
          next false unless file

          file == "Pipfile" || file == "pyproject.toml" || file.end_with?(".in") || file.end_with?(".txt")
        end

        requirement&.requirement_string
      end

      sig { returns(String) }
      def unlocked_requirement_string
        lower_bound_req = updated_version_req_lower_bound

        # Add the latest_version as an upper bound. This means
        # ignore conditions are considered when checking for the latest
        # resolvable version.
        #
        # NOTE: This isn't perfect. If v2.x is ignored and v3 is out but
        # unresolvable then the `latest_version` will be v3, and
        # we won't be ignoring v2.x releases like we should be.
        return lower_bound_req if latest_version.nil?
        return lower_bound_req unless Python::Version.correct?(latest_version)

        lower_bound_req + ",<=#{latest_version}"
      end

      sig { returns(String) }
      def updated_version_req_lower_bound
        return ">=#{dependency.version}" if dependency.version

        version_for_requirement = requirements
                                  .filter_map(&:requirement_string)
                                  .reject { |req_string| req_string.start_with?("<") }
                                  .select { |req_string| req_string.match?(VERSION_REGEX) }
                                  .map { |req_string| req_string.match(VERSION_REGEX).to_s }
                                  .select { |version| Python::Version.correct?(version) }
                                  .max_by { |version| Python::Version.new(version) }

        ">=#{version_for_requirement || 0}"
      end

      sig { returns(T.nilable(Gem::Version)) }
      def fetch_latest_version
        latest_version_finder.latest_version
      end

      sig { returns(LatestVersionFinder) }
      def latest_version_finder
        @latest_version_finder ||= T.let(
          LatestVersionFinder.new(
            dependency: dependency,
            dependency_files: dependency_files,
            credentials: credentials,
            ignored_versions: ignored_versions,
            raise_on_ignored: @raise_on_ignored,
            cooldown_options: @update_cooldown,
            security_advisories: security_advisories
          ),
          T.nilable(LatestVersionFinder)
        )
      end

      sig { returns(T::Boolean) }
      def poetry_based?
        updating_pyproject? && (pyproject_document.poetry? || locked_poetry_build_backend?)
      end

      sig { returns(T::Boolean) }
      def locked_poetry_build_backend?
        !poetry_lock.nil? && pyproject_document.poetry_build_backend?
      end

      sig { returns(T::Boolean) }
      def library?
        return @is_library unless @is_library.nil?

        @is_library = T.let(check_pypi_for_library_match, T.nilable(T::Boolean))
        @is_library || false
      end

      sig { returns(T::Boolean) }
      def check_pypi_for_library_match
        return false unless updating_pyproject?

        metadata = library_details
        name = metadata&.name
        return false unless name

        local_description = metadata.description
        has_library_metadata = !local_description.nil?

        return has_library_metadata if credentials.any? { |c| c["type"] == "python_index" && c.replaces_base? }

        begin
          response = Dependabot::RegistryClient.get(
            url: "https://pypi.org/pypi/#{normalised_name(name)}/json/"
          )
          return has_library_metadata unless response.status == 200

          return true if local_description.nil?

          pypi_summary(response.body) == local_description
        rescue Excon::Error::Timeout, Excon::Error::Socket, URI::InvalidURIError
          has_library_metadata
        end
      end

      sig { params(body: String).returns(T.nilable(String)) }
      def pypi_summary(body)
        metadata = T.cast(JSON.parse(body), Object)
        raise TypeError, "PyPI metadata must be an object" unless metadata.is_a?(Hash)

        info = T.cast(metadata["info"], Object)
        return if info.nil?
        raise TypeError, "PyPI info must be an object" unless info.is_a?(Hash)

        summary = T.cast(info["summary"], Object)
        return if summary.nil?
        return summary if summary.is_a?(String)

        raise TypeError, "PyPI info.summary must be a string"
      end

      sig { returns(T::Boolean) }
      def updating_pipfile?
        requirement_files.any?("Pipfile")
      end

      sig { returns(T::Boolean) }
      def updating_pyproject?
        requirement_files.any?("pyproject.toml")
      end

      sig { returns(T::Boolean) }
      def updating_in_file?
        requirement_files.any? { |f| f.end_with?(".in") }
      end

      sig { returns(T::Boolean) }
      def updating_requirements_file?
        requirement_files.any? { |f| f =~ /\.txt$|\.in$/ }
      end

      sig { returns(T::Array[String]) }
      def requirement_files
        requirements.filter_map(&:file)
      end

      sig { returns(T::Array[Dependabot::DependencyRequirement]) }
      def requirements
        dependency.requirements
      end

      sig { params(name: String).returns(String) }
      def normalised_name(name)
        NameNormaliser.normalise(name)
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def pipfile
        dependency_files.find { |f| f.name == "Pipfile" }
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def pipfile_lock
        dependency_files.find { |f| f.name == "Pipfile.lock" }
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def pyproject
        dependency_files.find { |f| f.name == "pyproject.toml" }
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def poetry_lock
        dependency_files.find { |f| f.name == "poetry.lock" }
      end

      sig { returns(T.nilable(PyprojectDocument::ProjectMetadata)) }
      def library_details
        @library_details ||= T.let(
          pyproject_document.poetry_metadata ||
            pyproject_document.project_metadata ||
            pyproject_document.build_system_metadata,
          T.nilable(PyprojectDocument::ProjectMetadata)
        )
      end

      sig { returns(PyprojectDocument) }
      def pyproject_document
        @pyproject_document ||= T.let(
          PyprojectDocument.from_content(T.must(T.must(pyproject).content)),
          T.nilable(PyprojectDocument)
        )
      end

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      def pip_compile_files
        dependency_files.select { |f| f.name.end_with?(".in") }
      end
    end
  end
end

Dependabot::UpdateCheckers.register("pip", Dependabot::Python::UpdateChecker)
