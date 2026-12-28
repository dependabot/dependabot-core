# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/dependency_graphers/base"
require "dependabot/python/file_parser/poetry_lock"
require "dependabot/python/file_parser/pyproject_document"
require "dependabot/python/name_normaliser"
require "dependabot/python/requirement"
require "dependabot/python/version"

module Dependabot
  module Python
    class DependencyGrapher < Dependabot::DependencyGraphers::Base
      # Poetry can lock one package at several versions, each behind its own environment marker (for example, one
      # version per Python version range). The file parser keeps one version per package name, so this resolves
      # every version that the lockfile pins, and links each one to the packages that it depends on.
      class PoetryLockResolver
        extend T::Sig

        # The file parser selects Poetry whenever a poetry.lock is present, but it reads the lockfile only when
        # pyproject.toml declares a Poetry project. A stray poetry.lock next to pip manifests must not add versions.
        sig do
          params(
            lockfile: T.nilable(Dependabot::DependencyFile),
            manifest: T.nilable(Dependabot::DependencyFile)
          ).returns(T.nilable(PoetryLockResolver))
        end
        def self.for_project(lockfile:, manifest:)
          return unless lockfile && manifest

          document = FileParser::PyprojectDocument.from_file(manifest)
          new(lockfile) if document.poetry? || document.poetry_build_backend?
        end

        sig { params(lockfile: Dependabot::DependencyFile).void }
        def initialize(lockfile)
          packages = FileParser::PoetryLock.from_file(lockfile).packages

          index_packages, non_index_packages = packages.partition(&:from_index?)
          @versions_by_name = T.let(versions_by_name(index_packages), T::Hash[String, T::Array[String]])
          @non_index_versions_by_name = T.let(versions_by_name(non_index_packages), T::Hash[String, T::Array[String]])
          @child_names_by_package = T.let(
            child_names_by_package(packages),
            T::Hash[String, T::Hash[String, T::Array[String]]]
          )
          @production_by_package = T.let(
            production_by_package(index_packages),
            T::Hash[String, T::Hash[String, T.nilable(T::Boolean)]]
          )
        end

        sig do
          params(
            dependencies: T::Array[Dependabot::Dependency],
            with_subdependencies: T::Boolean,
            purl_for: T.proc.params(dependency: Dependabot::Dependency).returns(String)
          ).returns(T::Hash[String, Dependabot::DependencyGraphers::ResolvedDependency])
        end
        def resolved_dependencies(dependencies, with_subdependencies:, &purl_for)
          dependencies_by_name = dependencies.to_h { |dependency| [dependency.name, dependency] }

          dependencies.each_with_object({}) do |dependency, resolved|
            locked_versions_of(dependency).each do |locked_dependency|
              purl = yield(locked_dependency)
              children = with_subdependencies ? locked_children_of(locked_dependency, dependencies_by_name) : []

              resolved[purl] = Dependabot::DependencyGraphers::ResolvedDependency.new(
                package_url: purl,
                direct: direct?(dependency, locked_dependency),
                runtime: runtime?(dependency, locked_dependency),
                dependencies: children.map(&purl_for).uniq
              )
            end
          end
        end

        private

        # The file parser merges the requirements of all locked versions of a name, so a version that only a
        # subdependency needs would look like a direct dependency. A locked version is direct only if a requirement in
        # pyproject.toml allows it.
        sig { params(dependency: Dependabot::Dependency, locked_dependency: Dependabot::Dependency).returns(T::Boolean) }
        def direct?(dependency, locked_dependency)
          return dependency.top_level? if locked_dependency.equal?(dependency) || !dependency.top_level?

          version = locked_dependency.version
          return true unless version && Python::Version.correct?(version)

          dependency.requirements.any? { |requirement| allows?(requirement.requirement, Python::Version.new(version)) }
        end

        # Git and path sources have no requirement, and a requirement that we cannot parse may allow the version.
        sig { params(requirement: T.nilable(T.any(String, Symbol)), version: Python::Version).returns(T::Boolean) }
        def allows?(requirement, version)
          return true unless requirement.is_a?(String)

          Python::Requirement.requirements_array(requirement).any? { |req| req.satisfied_by?(version) }
        rescue Gem::Requirement::BadRequirementError
          true
        end

        # The file parser merges the groups of all locked versions of a name, so a version that only a dev group
        # installs would look like a production version. We use the groups that the lockfile gives for each version.
        sig { params(dependency: Dependabot::Dependency, locked_dependency: Dependabot::Dependency).returns(T::Boolean) }
        def runtime?(dependency, locked_dependency)
          return dependency.production? if locked_dependency.equal?(dependency)

          production = @production_by_package.fetch(dependency.name, {})[locked_dependency.version.to_s]
          production.nil? ? dependency.production? : production
        end

        # Returns one copy of the dependency for each version that the lockfile pins from a package index, spelled as
        # in the lockfile. The parser can select the version of a local or VCS entry with the same name, so that
        # version is replaced with the index versions too. Returns the dependency itself when the lockfile does not
        # pin the version that the parser selected, or pins the package only outside a package index.
        sig { params(dependency: Dependabot::Dependency).returns(T::Array[Dependabot::Dependency]) }
        def locked_versions_of(dependency)
          versions = @versions_by_name.fetch(dependency.name, [])
          return [dependency] if versions.empty? || versions == [dependency.version]
          return [dependency] unless selected_version_locked?(dependency, versions)

          versions.map do |version|
            Dependabot::Dependency.new(
              name: dependency.name,
              version: version,
              requirements: dependency.requirements,
              package_manager: dependency.package_manager,
              metadata: dependency.metadata,
              subdependency_metadata: dependency.subdependency_metadata
            )
          end
        end

        # A package can depend on a package that is locked at several versions. We link it to every version
        # because each version applies to a different environment.
        sig do
          params(
            dependency: Dependabot::Dependency,
            dependencies_by_name: T::Hash[String, Dependabot::Dependency]
          ).returns(T::Array[Dependabot::Dependency])
        end
        def locked_children_of(dependency, dependencies_by_name)
          child_names_of(dependency).flat_map do |child_name|
            child = dependencies_by_name[child_name]
            child ? locked_versions_of(child) : []
          end
        end

        sig { params(dependency: Dependabot::Dependency, index_versions: T::Array[String]).returns(T::Boolean) }
        def selected_version_locked?(dependency, index_versions)
          !locked_spelling_of(dependency.version, index_versions).nil? ||
            !locked_spelling_of(dependency.version, @non_index_versions_by_name.fetch(dependency.name, [])).nil?
        end

        # Uses the children of every locked version when the lockfile does not pin the dependency's version.
        sig { params(dependency: Dependabot::Dependency).returns(T::Array[String]) }
        def child_names_of(dependency)
          child_names_by_version = @child_names_by_package.fetch(dependency.name, {})
          version = locked_spelling_of(dependency.version, child_names_by_version.keys)
          return child_names_by_version.fetch(version) if version

          child_names_by_version.values.flatten.uniq
        end

        # The manifest can spell a pinned version differently from the lockfile (for example `v2.32.5` and `2.32.5`).
        sig { params(version: T.nilable(String), locked_versions: T::Array[String]).returns(T.nilable(String)) }
        def locked_spelling_of(version, locked_versions)
          return if version.nil?
          return version if locked_versions.include?(version)
          return unless Python::Version.correct?(version)

          locked_versions.find do |locked_version|
            Python::Version.correct?(locked_version) && Python::Version.new(locked_version) == Python::Version.new(version)
          end
        end

        sig do
          params(packages: T::Array[FileParser::PoetryLock::Package]).returns(T::Hash[String, T::Array[String]])
        end
        def versions_by_name(packages)
          versions = T.let({}, T::Hash[String, T::Array[String]])
          packages.each do |package|
            name = NameNormaliser.normalise(package.name)
            versions[name] = versions.fetch(name, []) | [package.version]
          end
          versions
        end

        # When several entries lock the same version, the version is in production if any of them is.
        sig do
          params(packages: T::Array[FileParser::PoetryLock::Package])
            .returns(T::Hash[String, T::Hash[String, T.nilable(T::Boolean)]])
        end
        def production_by_package(packages)
          production = T.let({}, T::Hash[String, T::Hash[String, T.nilable(T::Boolean)]])
          packages.each do |package|
            by_version = production[NameNormaliser.normalise(package.name)] ||= {}
            known = [by_version[package.version], package.production].compact
            by_version[package.version] = known.empty? ? nil : known.any?
          end
          production
        end

        sig do
          params(packages: T::Array[FileParser::PoetryLock::Package])
            .returns(T::Hash[String, T::Hash[String, T::Array[String]]])
        end
        def child_names_by_package(packages)
          child_names = T.let({}, T::Hash[String, T::Hash[String, T::Array[String]]])
          packages.each do |package|
            name = NameNormaliser.normalise(package.name)
            child_names_by_version = child_names.fetch(name, {})
            child_names_by_version[package.version] = child_names_by_version.fetch(package.version, []) |
                                                      package.dependency_names.map { |n| NameNormaliser.normalise(n) }
            child_names[name] = child_names_by_version
          end
          child_names
        end
      end
    end
  end
end
