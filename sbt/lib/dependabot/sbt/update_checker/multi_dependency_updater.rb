# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/dependency"
require "dependabot/sbt/file_parser"
require "dependabot/sbt/update_checker"

module Dependabot
  module Sbt
    class UpdateChecker < Dependabot::UpdateCheckers::Base
      # Updates every dependency whose version comes from the same val, such as
      # `val zioVersion = "2.1.0"` used by both zio and zio-test. The val is only
      # rewritten if, for each of them, the target version is listed and its jar
      # is published.
      class MultiDependencyUpdater
        extend T::Sig

        require_relative "version_finder"
        require_relative "requirements_updater"

        sig do
          params(
            requirement: Dependabot::DependencyRequirement,
            other: Dependabot::DependencyRequirement
          ).returns(T::Boolean)
        end
        def self.shared_property?(requirement, other)
          property_name = requirement.metadata_string("property_name")
          return false unless property_name

          property_name == other.metadata_string("property_name") &&
            requirement.metadata_string("property_source") == other.metadata_string("property_source")
        end

        sig do
          params(
            dependency: Dependabot::Dependency,
            dependency_files: T::Array[Dependabot::DependencyFile],
            credentials: T::Array[Dependabot::Credential],
            target_version_details: T.nilable(T::Hash[Symbol, Object])
          ).void
        end
        def initialize(
          dependency:,
          dependency_files:,
          credentials:,
          target_version_details:
        )
          @dependency = dependency
          @dependency_files = dependency_files
          @credentials = credentials

          version = target_version_details&.fetch(:version, nil)
          @target_version = T.let(
            version.is_a?(Dependabot::Version) ? version : nil,
            T.nilable(Dependabot::Version)
          )
          source_url = target_version_details&.fetch(:source_url, nil)
          @source_url = T.let(source_url.is_a?(String) ? source_url : nil, T.nilable(String))

          @update_possible = T.let(nil, T.nilable(T::Boolean))
          @updated_dependencies = T.let(nil, T.nilable(T::Array[Dependabot::Dependency]))
          @dependencies_to_update = T.let(nil, T.nilable(T::Array[Dependabot::Dependency]))
          @property_requirements = T.let(nil, T.nilable(T::Array[Dependabot::DependencyRequirement]))
        end

        sig { returns(T::Boolean) }
        def update_possible?
          return false unless target_version
          return @update_possible unless @update_possible.nil?

          @update_possible = dependencies_to_update.all? { |dep| target_version_published_for?(dep) }
        end

        sig { returns(T::Array[Dependabot::Dependency]) }
        def updated_dependencies
          raise "Update not possible!" unless update_possible?

          @updated_dependencies ||=
            dependencies_to_update.map do |dep|
              Dependency.new(
                name: dep.name,
                version: target_version.to_s,
                requirements: updated_requirements(dep),
                previous_version: dep.version,
                previous_requirements: dep.requirements,
                package_manager: dep.package_manager
              )
            end
        end

        private

        sig { returns(Dependabot::Dependency) }
        attr_reader :dependency

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        attr_reader :dependency_files

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig { returns(T.nilable(Dependabot::Version)) }
        attr_reader :target_version

        sig { returns(T.nilable(String)) }
        attr_reader :source_url

        # The dependency being updated already passed this check when its target
        # version was chosen, so only the others sharing the val are checked here.
        sig { params(dep: Dependabot::Dependency).returns(T::Boolean) }
        def target_version_published_for?(dep)
          return true if dep.name == dependency.name

          VersionFinder.new(
            dependency: dep,
            dependency_files: dependency_files,
            credentials: credentials,
            ignored_versions: [],
            security_advisories: []
          ).version_published?(T.must(target_version))
        end

        sig { returns(T::Array[Dependabot::Dependency]) }
        def dependencies_to_update
          @dependencies_to_update ||=
            Sbt::FileParser.new(dependency_files: dependency_files, source: nil).parse.select do |dep|
              dep.requirements.any? do |req|
                property_requirements.any? { |prop_req| self.class.shared_property?(req, prop_req) }
              end
            end
        end

        sig { returns(T::Array[Dependabot::DependencyRequirement]) }
        def property_requirements
          @property_requirements ||= dependency.requirements.select { |req| req.metadata_string("property_name") }
        end

        sig { params(dep: Dependabot::Dependency).returns(T::Array[Dependabot::DependencyRequirement]) }
        def updated_requirements(dep)
          property_names = property_requirements.filter_map { |req| req.metadata_string("property_name") }

          RequirementsUpdater.new(
            requirements: dep.requirements,
            latest_version: target_version.to_s,
            source_url: source_url,
            properties_to_update: property_names
          ).updated_requirements
        end
      end
    end
  end
end
