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
    # These rules can only be evaluated once an update checker has resolved the latest version, because
    # they compare the semver level of the update that is actually available against the levels the group
    # accepts. Every other group rule is applied earlier, while the group is being assembled.
    #
    # The caller supplies the "requirements to unlock" calculation as a block so it is only performed for
    # the ecosystems that need it, since it is an expensive operation.
    class SemverGroupingRules
      extend T::Sig

      sig { params(job: Dependabot::Job).void }
      def initialize(job:)
        @job = job
      end

      # This method applies "SemVer Grouping" rules: if the latest update is greater than the update-types,
      # then it should not be in the group, but be an individual PR, or in another group that fits it.
      # SemVer Grouping rules have to be applied after we have a checker, because we need to know the latest version.
      # Other rules are applied earlier in the process.
      # rubocop:disable Metrics/AbcSize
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

        if job.package_manager == "cargo"
          return cargo_allow_grouping?(group, dependency, checker, requirements_to_unlock)
        end

        version_class = Dependabot::Utils.version_class_for_package_manager(job.package_manager)
        unless version_class.correct?(dependency.version.to_s) && version_class.correct?(checker.latest_version)
          return false
        end

        version = version_class.new(dependency.version.to_s)
        latest_version = version_class.new(checker.latest_version)

        # Not every version class implements .major, .minor, .patch so we calculate it here from the segments
        latest = semver_segments(latest_version)
        current = semver_segments(version)
        # Ensure that semver components are of the same type and can be compared with each other.
        return false unless %i(major minor patch).all? { |k| current[k].instance_of?(latest[k].class) }

        return update_types.include?("major") if T.must(latest[:major]) > T.must(current[:major])
        return update_types.include?("minor") if T.must(latest[:minor]) > T.must(current[:minor])
        return update_types.include?("patch") if T.must(latest[:patch]) > T.must(current[:patch])

        # some ecosystems don't do semver exactly, so anything lower gets individual for now
        false
      end
      # rubocop:enable Metrics/AbcSize

      private

      sig { returns(Dependabot::Job) }
      attr_reader :job

      sig do
        params(
          group: Dependabot::DependencyGroup,
          dependency: Dependabot::Dependency,
          checker: Dependabot::UpdateCheckers::Base,
          requirements_to_unlock: T.proc.returns(Symbol)
        ).returns(T::Boolean)
      end
      def cargo_allow_grouping?(group, dependency, checker, requirements_to_unlock)
        case dependency.metadata[:all_versions]
        when Array
          return cargo_locked_line_updates_allowed?(group, dependency, checker, requirements_to_unlock)
        end

        version_class = Dependabot::Utils.version_class_for_package_manager("cargo")
        current_version = dependency.version.to_s
        latest_version = checker.latest_version
        return false unless version_class.correct?(current_version) && version_class.correct?(latest_version)

        cargo_update_type_allowed?(group, version_class.new(current_version), version_class.new(latest_version)) do
          cargo_fallback_version(checker, requirements_to_unlock)
        end
      end

      # Return the verified fallback version, or nil if grouping should
      # continue using the latest eligible version.
      sig do
        params(
          checker: Dependabot::UpdateCheckers::Base,
          requirements_to_unlock: T.proc.returns(Symbol)
        ).returns(T.nilable(String))
      end
      def cargo_fallback_version(checker, requirements_to_unlock)
        return if checker.dependency.top_level? || checker.vulnerable?
        return unless checker.dependency.metadata_boolean(:cargo_upgrades_excluded_by_cooldown) ||
                      cargo_ignore_rules_may_block_upgrades?(checker)

        requirements = requirements_to_unlock.call
        return if requirements == :update_not_possible

        update = checker.updated_dependencies(requirements_to_unlock: requirements).first
        update.version if update && update.metadata[:cargo_precise_fallback] == true
      end

      sig { params(checker: Dependabot::UpdateCheckers::Base).returns(T::Boolean) }
      def cargo_ignore_rules_may_block_upgrades?(checker)
        locked_version = checker.dependency.numeric_version
        return checker.ignored_versions.any? unless locked_version

        checker.ignore_requirements.any? do |requirement|
          T.cast(requirement, Dependabot::Cargo::Requirement).may_match_upgrade?(locked_version)
        end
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

      # A verified fallback may have a different update type from the latest eligible version.
      sig do
        params(
          group: Dependabot::DependencyGroup,
          version: Gem::Version,
          latest_version: Gem::Version,
          fallback_version_resolver: T.nilable(T.proc.returns(T.nilable(String)))
        ).returns(T::Boolean)
      end
      def cargo_update_type_allowed?(group, version, latest_version, &fallback_version_resolver)
        return true unless Dependabot::Cargo::Version.respond_to?(:update_type)

        actual_update_type = Dependabot::Cargo::Version.update_type(version.to_s, latest_version.to_s)
        group_update_types = group.update_types
        return true unless group_update_types

        if fallback_version_resolver &&
           cargo_fallback_can_change_grouping?(version, actual_update_type, group_update_types)
          target = yield
          actual_update_type = Dependabot::Cargo::Version.update_type(version.to_s, target) if target
        end

        group_update_types.include?(actual_update_type)
      end

      # A fallback cannot exceed the latest eligible version.
      # Skip resolution when all potential update types have
      # the same group membership.
      sig { params(version: Gem::Version, latest_type: String, update_types: T::Array[String]).returns(T::Boolean) }
      def cargo_fallback_can_change_grouping?(version, latest_type, update_types)
        # A patch update can only fall back to another patch.
        return false if latest_type == "patch"

        # Every upgrade from a stable 0.0.x is breaking, unlike a prerelease becoming stable.
        return false if version.segments.first(2) == [0, 0] && !version.prerelease?

        accepts_latest = update_types.include?(latest_type)
        accepts_patch = update_types.include?("patch")
        return true if accepts_latest != accepts_patch

        # A major update can also fall back to a minor, but Cargo has no minor updates before 1.0.
        return false unless latest_type == "major" && version.segments.first.to_i.positive?

        accepts_minor = update_types.include?("minor")
        accepts_latest != accepts_minor
      end
    end
  end
end
