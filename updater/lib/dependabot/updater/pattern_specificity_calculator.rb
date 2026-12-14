# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "wildcard_matcher"
require "dependabot/dependency_group"

module Dependabot
  class Updater
    # PatternSpecificityCalculator handles the calculation of pattern specificity scores
    # for dependency group patterns. This enables proper prioritization when a dependency
    # matches multiple groups, ensuring it's only processed by the most specific group.
    #
    # When an `update_type` ("major"|"minor"|"patch") is provided, groups that declare
    # `rules["update-types"]` must include that update_type to be considered as candidates
    # for specificity comparison.
    # When an `applies_to` ("version-updates"|"security-updates") is provided, only groups
    # whose `applies_to` matches will be considered.
    #
    # Specificity scoring hierarchy:
    # - Explicit group members: 1000 (highest)
    # - Exact pattern matches: 1000
    # - Patterns without wildcards: 500
    # - Patterns with wildcards: 100 - (wildcard_count * 10) + length_bonus
    # - Universal wildcard '*': 1 (lowest)
    # - No patterns: 0 (lower than any pattern match)
    class PatternSpecificityCalculator
      extend T::Sig

      EXACT_MATCH_SCORE = 1000
      EXPLICIT_MEMBER_SCORE = EXACT_MATCH_SCORE
      NO_WILDCARDS_SCORE = 500
      NO_PATTERNS_SCORE = 0
      WILDCARD_BASE_SCORE = 100
      WILDCARD_PENALTY = 10
      UNIVERSAL_WILDCARD_SCORE = 1
      MINIMUM_SCORE = 1
      LENGTH_BONUS_THRESHOLD = 5
      UPDATE_TYPES = %w(major minor patch).freeze

      class OwnershipContext < T::Struct
        const :current_owner, Dependabot::DependencyGroup
        const :dependency, Dependabot::Dependency
        const :groups, T::Array[Dependabot::DependencyGroup]
        const :contains_checker,
              T.proc.params(
                group: Dependabot::DependencyGroup,
                dep: Dependabot::Dependency,
                directory: T.nilable(String)
              ).returns(T::Boolean)
        const :directory, T.nilable(String)
        const :applies_to, T.nilable(String)
        const :update_type_provided, T::Boolean
      end

      sig do
        params(
          current_group: Dependabot::DependencyGroup,
          dep: Dependabot::Dependency,
          groups: T::Array[Dependabot::DependencyGroup],
          contains_checker:
            T.proc.params(
              group: Dependabot::DependencyGroup,
              dep: Dependabot::Dependency,
              directory: T.nilable(String)
            ).returns(T::Boolean),
          directory: T.nilable(String),
          applies_to: T.nilable(String),
          update_type: T.nilable(String),
          ignore_explicit_assignment: T::Boolean
        ).returns(T::Boolean)
      end
      def dependency_belongs_to_more_specific_group?(
        current_group,
        dep,
        groups,
        contains_checker,
        directory,
        applies_to: nil,
        update_type: nil,
        ignore_explicit_assignment: false
      )
        !find_most_specific_group_name(
          current_group,
          dep,
          groups,
          contains_checker,
          directory,
          applies_to:,
          update_type:,
          ignore_explicit_assignment:
        ).nil?
      end

      sig do
        params(
          current_group: Dependabot::DependencyGroup,
          dep: Dependabot::Dependency,
          groups: T::Array[Dependabot::DependencyGroup],
          contains_checker:
            T.proc.params(
              group: Dependabot::DependencyGroup,
              dep: Dependabot::Dependency,
              directory: T.nilable(String)
            ).returns(T::Boolean),
          directory: T.nilable(String),
          applies_to: T.nilable(String),
          update_type: T.nilable(String),
          ignore_explicit_assignment: T::Boolean
        ).returns(T.nilable(String))
      end
      def find_most_specific_group_name(
        current_group,
        dep,
        groups,
        contains_checker,
        directory,
        applies_to: nil,
        update_type: nil,
        ignore_explicit_assignment: false
      )
        return nil unless groups.include?(current_group)
        return nil if excluded_by_group?(current_group, dep.name)

        current_owner = parent_group_for(current_group, dep, groups)
        return nil if !ignore_explicit_assignment && explicitly_assigned_current_group?(
          current_group, current_owner, dep, applies_to, update_type
        )

        update_types = update_type ? [update_type] : supported_update_types(current_owner)
        context = OwnershipContext.new(
          current_owner: current_owner,
          dependency: dep,
          groups: groups,
          contains_checker: contains_checker,
          directory: directory,
          applies_to: applies_to,
          update_type_provided: !update_type.nil?
        )
        competing_group = T.let(nil, T.nilable(Dependabot::DependencyGroup))

        update_types.each do |type|
          owners = owners_for_update_type(context, type)
          return nil if owners.include?(current_owner)

          competing_group ||= owners.first
        end

        competing_group&.name
      end

      private

      sig do
        params(
          context: OwnershipContext,
          update_type: String
        ).returns(T::Array[Dependabot::DependencyGroup])
      end
      def owners_for_update_type(context, update_type)
        candidates = context.groups.select do |group|
          next false unless group_matches_owner_context?(group, context, update_type)

          ownership_score(group, context).positive? || patternless_owner_candidate?(group, context)
        end
        pattern_groups, patternless_groups = candidates.partition { |group| ownership_score(group, context).positive? }

        first_patternless_group = patternless_groups.first
        if first_patternless_group && candidates.first == first_patternless_group
          return [first_patternless_group] if context.update_type_provided

          return patternless_groups
        end

        most_specific_group = pattern_groups.max_by { |group| ownership_score(group, context) }
        most_specific_group ? [most_specific_group] : []
      end

      sig { params(group: Dependabot::DependencyGroup, context: OwnershipContext, update_type: String).returns(T::Boolean) }
      def group_matches_owner_context?(group, context, update_type)
        !excluded_by_group?(group, context.dependency.name) &&
          applies_to_allowed?(group, context.applies_to) &&
          update_type_allowed?(group, update_type) &&
          context.contains_checker.call(group, context.dependency, context.directory) &&
          parent_group_for(group, context.dependency, context.groups) == group
      end

      sig { params(group: Dependabot::DependencyGroup, context: OwnershipContext).returns(T::Boolean) }
      def patternless_owner_candidate?(group, context)
        group == context.current_owner ||
          group.group_by_dependency_name? ||
          group.dependencies.any? do |member|
            member.name == context.dependency.name &&
              File.expand_path(member.directory || context.dependency.directory || context.directory || "/") ==
                File.expand_path(context.dependency.directory || context.directory || "/")
          end
      end

      sig { params(group: Dependabot::DependencyGroup, context: OwnershipContext).returns(Integer) }
      def ownership_score(group, context)
        score = pattern_score(group, context.dependency)
        return score if score.positive?

        if group.patterns&.any? == true &&
           context.current_owner.patterns&.any? == true &&
           group.dependencies.include?(context.dependency)
          return EXPLICIT_MEMBER_SCORE
        end

        0
      end

      sig do
        params(
          group: Dependabot::DependencyGroup
        ).returns(T::Array[String])
      end
      def supported_update_types(group)
        types = group.update_types
        return UPDATE_TYPES unless types

        types.select { |type| UPDATE_TYPES.include?(type) }
      end

      sig do
        params(
          group: Dependabot::DependencyGroup,
          dep: Dependabot::Dependency,
          groups: T::Array[Dependabot::DependencyGroup]
        ).returns(Dependabot::DependencyGroup)
      end
      def parent_group_for(group, dep, groups)
        return group unless group.group_by_dependency_name?

        parent_name = Dependabot::DependencyGroup.parent_name_from_subgroup(
          subgroup_name: group.name,
          dependency_name: dep.name
        )
        return group unless parent_name

        groups.find { |candidate| candidate.name == parent_name && candidate.group_by_dependency_name? } || group
      end

      sig do
        params(
          current_group: Dependabot::DependencyGroup,
          current_owner: Dependabot::DependencyGroup,
          dep: Dependabot::Dependency,
          applies_to: T.nilable(String),
          update_type: T.nilable(String)
        ).returns(T::Boolean)
      end
      def explicitly_assigned_current_group?(current_group, current_owner, dep, applies_to, update_type)
        current_owner == current_group &&
          current_group.dependencies.include?(dep) &&
          applies_to_allowed?(current_owner, applies_to) &&
          update_type_allowed?(current_owner, update_type)
      end

      sig { params(group: Dependabot::DependencyGroup, dep: Dependabot::Dependency).returns(Integer) }
      def pattern_score(group, dep)
        return 0 if excluded_by_group?(group, dep.name)

        patterns = group.patterns
        return NO_PATTERNS_SCORE unless patterns

        matching_patterns = patterns.select { |pattern| WildcardMatcher.match?(pattern, dep.name) }
        return 0 if matching_patterns.empty?

        matching_patterns.map { |pattern| calculate_pattern_specificity(pattern, dep.name) }.max || 0
      end
      public :pattern_score

      sig { params(pattern: String, dep_name: String).returns(Integer) }
      def calculate_pattern_specificity(pattern, dep_name)
        return EXACT_MATCH_SCORE if pattern == dep_name
        return UNIVERSAL_WILDCARD_SCORE if pattern == "*"

        wildcard_count = pattern.count("*")
        return NO_WILDCARDS_SCORE if wildcard_count.zero?

        specificity = WILDCARD_BASE_SCORE - (wildcard_count * WILDCARD_PENALTY)
        length_bonus = [pattern.length - LENGTH_BONUS_THRESHOLD, 0].max

        [specificity + length_bonus, MINIMUM_SCORE].max
      end

      sig { params(group: Dependabot::DependencyGroup, dep_name: String).returns(T::Boolean) }
      def excluded_by_group?(group, dep_name)
        exclude_patterns = group.exclude_patterns
        return false unless exclude_patterns

        exclude_patterns.any? { |pattern| WildcardMatcher.match?(pattern, dep_name) }
      end

      sig { params(group: Dependabot::DependencyGroup, update_type: T.nilable(String)).returns(T::Boolean) }
      def update_type_allowed?(group, update_type)
        return true if update_type.nil?

        group_update_types = group.update_types
        return true unless group_update_types

        group_update_types.include?(update_type)
      end

      sig { params(group: Dependabot::DependencyGroup, applies_to: T.nilable(String)).returns(T::Boolean) }
      def applies_to_allowed?(group, applies_to)
        return true if applies_to.nil?

        group_applies_to = group.applies_to if group.respond_to?(:applies_to)
        return true if group_applies_to.nil?

        group_applies_to == applies_to
      end
    end
  end
end
