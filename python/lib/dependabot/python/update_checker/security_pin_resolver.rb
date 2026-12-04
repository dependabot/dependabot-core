# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/credential"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/dependency_requirement"
require "dependabot/logger"
require "dependabot/security_advisory"
require "dependabot/shared_helpers"
require "dependabot/python/file_parser/python_requirement_parser"
require "dependabot/python/file_updater/requirement_file_updater"
require "dependabot/python/language_version_manager"
require "dependabot/python/native_requirements_resolver"
require "dependabot/python/requirements_file_parser"
require "dependabot/python/update_checker"
require "dependabot/python/version"

module Dependabot
  module Python
    class UpdateChecker
      # Plain pip has no lockfile, so a vulnerable transitive dependency is fixed by pinning it in the
      # requirements roots that install it.
      class SecurityPinResolver
        extend T::Sig

        sig do
          params(
            dependency: Dependabot::Dependency,
            dependency_files: T::Array[Dependabot::DependencyFile],
            credentials: T::Array[Dependabot::Credential],
            security_advisories: T::Array[Dependabot::SecurityAdvisory]
          ).void
        end
        def initialize(dependency:, dependency_files:, credentials:, security_advisories:)
          @dependency = dependency
          @dependency_files = dependency_files
          @credentials = credentials
          @security_advisories = security_advisories
        end

        # The pins that install `version` everywhere, or nil when pip can't install it in every root they affect.
        sig { params(version: Gem::Version).returns(T.nilable(T::Array[Dependabot::DependencyRequirement])) }
        def pin_requirements(version)
          return if affected_roots.empty?

          pin_files = affected_roots.map { |root| pin_file(root) }.uniq
          # A pin in a file other roots include with `-r` would make the package direct for all of them.
          return if pin_files.any? { |file| included_as_requirements?(file) }

          pins = pin_files.map { |file| pin(file, version) }
          pins if installs_safely?(pinned_files(pins, version), verification_roots(pin_files))
        end

        private

        sig { returns(Dependabot::Dependency) }
        attr_reader :dependency

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        attr_reader :dependency_files

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig { returns(T::Array[Dependabot::SecurityAdvisory]) }
        attr_reader :security_advisories

        # Only roots pip resolved are recorded, so hashed roots and roots that fell over are never pinned.
        sig { returns(T::Array[String]) }
        def affected_roots
          metadata = dependency.subdependency_metadata || []
          metadata.filter_map { |entry| T.cast(entry[:root], T.nilable(String)) }.uniq
        end

        sig { params(root: String).returns(String) }
        def pin_file(root)
          requirements_file_result.local_paths_from(root, edge_types: ["constraint"]).first || root
        end

        sig { params(file: String).returns(T::Boolean) }
        def included_as_requirements?(file)
          requirements_file_result.edges.any? { |edge| edge.to == file && edge.type == "requirement" }
        end

        sig { params(pin_files: T::Array[String]).returns(T::Array[String]) }
        def verification_roots(pin_files)
          including_roots = requirements_file_result.roots.select do |root|
            requirements_file_result.reachable_local_files([root]).intersect?(pin_files)
          end
          (affected_roots + including_roots).uniq
        end

        sig { params(file: String, version: Gem::Version).returns(Dependabot::DependencyRequirement) }
        def pin(file, version)
          Dependabot::DependencyRequirement.create(
            file: file,
            requirement: "==#{version}",
            groups: [],
            source: nil,
            metadata: { security_pin: true }
          )
        end

        sig do
          params(pins: T::Array[Dependabot::DependencyRequirement], version: Gem::Version)
            .returns(T::Array[Dependabot::DependencyFile])
        end
        def pinned_files(pins, version)
          pinned = FileUpdater::RequirementFileUpdater.new(
            dependencies: [
              Dependabot::Dependency.new(
                name: dependency.name,
                version: version.to_s,
                requirements: pins,
                previous_requirements: [],
                package_manager: "pip"
              )
            ],
            dependency_files: dependency_files,
            credentials: credentials
          ).updated_dependency_files
          dependency_files.map { |file| pinned.find { |f| f.name == file.name } || file }
        end

        sig { params(files: T::Array[Dependabot::DependencyFile], roots: T::Array[String]).returns(T::Boolean) }
        def installs_safely?(files, roots)
          resolver = NativeRequirementsResolver.new(
            dependency_files: files,
            credentials: credentials,
            requirements_file_result: requirements_file_result,
            language_version_manager: language_version_manager
          )
          roots.all? do |root|
            resolver.installed_dependencies(root).none? { |dep| dep.name == dependency.name && vulnerable?(dep) }
          end
        rescue SharedHelpers::HelperSubprocessFailed => e
          Dependabot.logger.info("Can't pin #{dependency.name} for a security update: #{e.message}")
          false
        end

        sig { params(dep: Dependabot::Dependency).returns(T::Boolean) }
        def vulnerable?(dep)
          version = Python::Version.new(T.must(dep.version))
          security_advisories.any? { |advisory| advisory.vulnerable?(version) }
        end

        sig { returns(RequirementsFileParser::Result) }
        def requirements_file_result
          @requirements_file_result ||= T.let(
            RequirementsFileParser.new(dependency_files: dependency_files).parse,
            T.nilable(RequirementsFileParser::Result)
          )
        end

        sig { returns(LanguageVersionManager) }
        def language_version_manager
          LanguageVersionManager.new(
            python_requirement_parser: FileParser::PythonRequirementParser.new(dependency_files: dependency_files)
          )
        end
      end
    end
  end
end
