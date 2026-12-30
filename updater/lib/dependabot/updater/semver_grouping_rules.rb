# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/dependency"
require "dependabot/dependency_group"
require "dependabot/utils"

module Dependabot
  class Updater
    # Applies a dependency group's "update-types" rules to a single dependency.
    #
    # These rules can only be evaluated once an update checker has resolved the target version, because
    # they compare the semver level of the update that is actually available against the levels the group
    # accepts. Every other group rule is applied earlier, while the group is being assembled.
    #
    # Lockfile-only updates cannot move past the manifest's requirements, so their level comes from the
    # highest version those requirements allow rather than from the latest version.
    #
    # The caller supplies the "requirements to unlock" calculation as a block so it is only performed for
    # the ecosystems that need it, since it is an expensive operation.
    class SemverGroupingRules
      extend T::Sig

      sig { params(job: Dependabot::Job).void }
      def initialize(job:)
        @job = job
      end

      sig do
        params(
          group: Dependabot::DependencyGroup,
          dependency: Dependabot::Dependency,
          checker: Dependabot::UpdateCheckers::Base,
          requirements_to_unlock: T.proc.returns(Symbol)
        )
          .returns(T::Boolean)
      end
      def allow_grouping?(group, dependency, checker, &requirements_to_unlock)
        update_types = group.update_types
        # There are no group rules defined, so this dependency can be included in the group.
        return true unless update_types

        if job.package_manager == "cargo" && dependency.metadata[:all_versions].is_a?(Array)
          return cargo_locked_line_updates_allowed?(group, dependency, checker, requirements_to_unlock)
        end

        version_class = Dependabot::Utils.version_class_for_package_manager(job.package_manager)
        return false unless version_class.correct?(dependency.version.to_s)

        version = version_class.new(dependency.version.to_s)
        target_version = lockfile_target_for(checker, version) if job.requirements_update_strategy&.lockfile_only?
        unless target_version
          latest = checker.latest_version
          return false unless version_class.correct?(latest)

          target_version = version_class.new(latest)
        end

        return cargo_update_type_allowed?(group, version, target_version) if job.package_manager == "cargo"

        semver_update_type_allowed?(update_types, version, target_version)
      end

      private

      sig { returns(Dependabot::Job) }
      attr_reader :job

      sig do
        params(checker: Dependabot::UpdateCheckers::Base, current_version: Dependabot::Version)
          .returns(T.nilable(Dependabot::Version))
      end
      def lockfile_target_for(checker, current_version)
        return if checker.requirements_unlocked_or_can_be? || checker.up_to_date?

        version_class = current_version.class
        resolved = checker.latest_resolvable_version_with_no_unlock
        return unless resolved && version_class.correct?(resolved)

        target = version_class.new(resolved)
        return unless target > current_version
        return target unless job.security_updates_only?

        # Do not move an update into a security group unless it fixes at least one active advisory.
        fixes_advisory = checker.security_advisories.any? do |advisory|
          advisory.vulnerable?(current_version) && !advisory.vulnerable?(target)
        end
        target if fixes_advisory
      end

      sig do
        params(update_types: T::Array[String], version: Gem::Version, target_version: Gem::Version).returns(T::Boolean)
      end
      def semver_update_type_allowed?(update_types, version, target_version)
        # Not every version class implements .major, .minor, .patch so we calculate it here from the segments
        target = semver_segments(target_version)
        current = semver_segments(version)
        # Ensure that semver components are of the same type and can be compared with each other.
        return false unless %i(major minor patch).all? { |k| current[k].instance_of?(target[k].class) }

        return update_types.include?("major") if T.must(target[:major]) > T.must(current[:major])
        return update_types.include?("minor") if T.must(target[:minor]) > T.must(current[:minor])
        return update_types.include?("patch") if T.must(target[:patch]) > T.must(current[:patch])

        # some ecosystems don't do semver exactly, so anything lower gets individual for now
        false
      end

      sig do
        params(
          group: Dependabot::DependencyGroup,
          dependency: Dependabot::Dependency,
          checker: Dependabot::UpdateCheckers::Base,
          requirements_to_unlock: T.proc.returns(Symbol)
        ).returns(T::Boolean)
      end
      def cargo_locked_line_updates_allowed?(group, dependency, checker, requirements_to_unlock)
        requirements = requirements_to_unlock.call
        return false if requirements == :update_not_possible

        updates = checker.updated_dependencies(requirements_to_unlock: requirements)
                         .select { |updated| updated.name.casecmp?(dependency.name) }
        return false if updates.empty?

        version_class = Dependabot::Utils.version_class_for_package_manager("cargo")
        updates.all? do |updated|
          previous_version = updated.previous_version
          version = updated.version
          next false unless previous_version && version
          next false unless version_class.correct?(previous_version) && version_class.correct?(version)

          cargo_update_type_allowed?(
            group,
            version_class.new(previous_version),
            version_class.new(version)
          )
        end
      end

      sig { params(version: Gem::Version).returns(T::Hash[Symbol, Integer]) }
      def semver_segments(version)
        {
          major: version.segments[0] || 0,
          minor: version.segments[1] || 0,
          patch: version.segments[2] || 0
        }
      end

      sig { params(group: Dependabot::DependencyGroup, version: Gem::Version, latest_version: Gem::Version).returns(T::Boolean) }
      def cargo_update_type_allowed?(group, version, latest_version)
        return true unless Dependabot::Cargo::Version.respond_to?(:update_type)

        actual_update_type = Dependabot::Cargo::Version.update_type(version.to_s, latest_version.to_s)
        group_update_types = group.update_types
        return true unless group_update_types

        group_update_types.include?(actual_update_type)
      end
    end
  end
end
