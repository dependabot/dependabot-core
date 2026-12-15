# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "wildcard_matcher"
require "dependabot/utils"
require "dependabot/dependency_attribution"
require "dependabot/dependency_change"
require "dependabot/dependency_group"
require "dependabot/dependency_snapshot"
require "dependabot/updater/pattern_specificity_calculator"
require "dependabot/updater/update_type_helper"

module Dependabot
  class Updater
    # GroupDependencySelector ensures consistent group dependency selection by filtering
    # dependencies to only include those that belong to the specified group and are
    # allowed by configuration. This prevents the "superset problem" where dependencies
    # outside the group were being included in group PRs during recreation or rebasing.
    #
    # Key responsibilities:
    # - Merges per-directory dependency changes with deduplication
    # - Filters dependencies to only include group-eligible ones (filter_to_group!)
    # - Detects dependency drift in updated files
    # - Provides comprehensive observability for debugging
    #
    # The class implements a two-layer filtering system:
    # 1. Group membership check via group.contains_dependency?
    # 2. Configuration compliance check via job.allowed_update?
    class GroupDependencySelector
      include UpdateTypeHelper
      extend T::Sig

      MAX_DEPENDENCIES_TO_LOG = 10

      sig { returns(Dependabot::DependencyGroup) }
      attr_reader :group

      sig { returns(Dependabot::DependencySnapshot) }
      attr_reader :snapshot

      sig { params(group: Dependabot::DependencyGroup, dependency_snapshot: Dependabot::DependencySnapshot).void }
      def initialize(group:, dependency_snapshot:)
        @group = group
        @snapshot = dependency_snapshot
        @source_directory = T.let(nil, T.nilable(String))
        @updated_dependencies = T.let([], T::Array[Dependabot::Dependency])
        @filtered_dependencies = T.let(nil, T.nilable(T::Array[Dependabot::Dependency]))
        @dependency_drift = T.let(nil, T.nilable(T::Array[String]))
        @specificity_calculator = T.let(PatternSpecificityCalculator.new, PatternSpecificityCalculator)
      end

      sig { params(changes_by_dir: T::Array[Dependabot::DependencyChange]).returns(Dependabot::DependencyChange) }
      def merge_per_directory!(changes_by_dir)
        return T.must(changes_by_dir.first) if changes_by_dir.length == 1

        merged_dependencies = deduplicate_dependencies(changes_by_dir)
        all_updated_files = collect_updated_files(changes_by_dir)
        merged_change = create_merged_change(changes_by_dir, merged_dependencies, all_updated_files)

        log_merge_stats(changes_by_dir.length, merged_dependencies.length)
        merged_change
      end

      sig do
        params(changes_by_dir: T::Array[Dependabot::DependencyChange]).returns(T::Array[Dependabot::DependencyFile])
      end
      def collect_updated_files(changes_by_dir)
        all_updated_files = T.let([], T::Array[Dependabot::DependencyFile])

        changes_by_dir.each do |change|
          all_updated_files.concat(change.updated_dependency_files)
        end

        all_updated_files.uniq { |f| [f.directory, f.name] }
      end

      sig do
        params(
          changes_by_dir: T::Array[Dependabot::DependencyChange],
          merged_dependencies: T::Array[Dependabot::Dependency],
          all_updated_files: T::Array[Dependabot::DependencyFile]
        ).returns(Dependabot::DependencyChange)
      end
      def create_merged_change(changes_by_dir, merged_dependencies, all_updated_files)
        base_change = T.must(changes_by_dir.first)
        DependencyChange.new(
          job: base_change.job,
          updated_dependencies: merged_dependencies,
          updated_dependency_files: all_updated_files
        )
      end

      sig { params(dependency_change: Dependabot::DependencyChange).void }
      def filter_to_group!(dependency_change)
        Dependabot.logger.info("Applying GroupDependencySelector filtering for group '#{group.name}'")

        original_count = dependency_change.updated_dependencies.length
        group_eligible_deps, filtered_out_deps = partition_dependencies(dependency_change)

        dependency_change.updated_dependencies.clear
        dependency_change.updated_dependencies.concat(group_eligible_deps)

        @filtered_dependencies = filtered_out_deps if filtered_out_deps.any?

        directory = dependency_change.job.source.directory || "."
        emit_filtering_metrics(directory, original_count, group_eligible_deps.length, filtered_out_deps.length)
        return log_filtered_dependencies(filtered_out_deps) if filtered_out_deps.any?

        Dependabot.logger.info("No dependencies were filtered out")
      end

      sig do
        params(
          dep: Dependabot::Dependency,
          job: Dependabot::Job,
          directory: String,
          allow_security_companion: T::Boolean
        ).returns(T::Boolean)
      end
      def eligible_for_group?(dep, job:, directory:, allow_security_companion: false)
        companion = allow_security_companion && security_update_companion?(dep, job)
        @group.contains?(dep) && allowed_by_config?(dep, job, security_companion: companion) &&
          !dependency_belongs_to_more_specific_group?(dep, directory)
      end

      sig { params(dep: Dependabot::Dependency, job: Dependabot::Job).returns(T::Boolean) }
      def security_fix?(dep, job)
        previous = dep.previous_version
        current = dep.version
        version_class = version_class_for(dep)
        return false unless previous && current && version_class&.correct?(previous) && version_class.correct?(current)

        advisories = job.security_advisories_for(dep)
        advisories.any? { |advisory| advisory.affects_version?(previous) } &&
          advisories.none? { |advisory| advisory.affects_version?(current) }
      end

      sig { params(dependency_change: Dependabot::DependencyChange).void }
      def annotate_dependency_drift!(dependency_change)
        dependency_drift = T.let([], T::Array[String])
        directory = dependency_change.job.source.directory || "."

        dependency_change.updated_dependency_files.each do |file|
          detected_drift = detect_file_dependency_drift(file, dependency_change.updated_dependencies)
          dependency_drift.concat(detected_drift)
        end

        return unless dependency_drift.any?

        @dependency_drift = dependency_drift
        emit_dependency_drift_metrics(directory, dependency_drift.length)
        log_dependency_drift(dependency_drift)
      end

      private

      sig { params(changes_by_dir: T::Array[Dependabot::DependencyChange]).returns(T::Array[Dependabot::Dependency]) }
      def deduplicate_dependencies(changes_by_dir)
        if @group.group_by_dependency_name?
          deduplicate_by_name_only(changes_by_dir)
        else
          deduplicate_by_directory_and_name(changes_by_dir)
        end
      end

      sig { params(changes_by_dir: T::Array[Dependabot::DependencyChange]).returns(T::Array[Dependabot::Dependency]) }
      def deduplicate_by_directory_and_name(changes_by_dir)
        deduplicate_dependencies_with_key(changes_by_dir) { |directory, dep| [directory, dep.name] }
      end

      sig { params(changes_by_dir: T::Array[Dependabot::DependencyChange]).returns(T::Array[Dependabot::Dependency]) }
      def deduplicate_by_name_only(changes_by_dir)
        directories_by_name = T.let({}, T::Hash[String, T::Array[String]])

        # Collect all directories per dependency name before deduplication
        changes_by_dir.each do |change|
          directory = change.job.source.directory || "."
          Array(change.updated_dependencies).each do |dep|
            directories_by_name[dep.name] ||= []
            T.must(directories_by_name[dep.name]) << directory
          end
        end

        merged = deduplicate_dependencies_with_key(changes_by_dir) { |_directory, dep| dep.name }

        # Annotate each surviving dependency with all directories where it was updated
        merged.each do |dep|
          dep.metadata[:updated_directories] = T.must(directories_by_name[dep.name]).uniq
        end

        merged
      end

      sig do
        type_parameters(:Key)
          .params(
            changes_by_dir: T::Array[Dependabot::DependencyChange],
            _blk: T.proc
                  .params(directory: String, dep: Dependabot::Dependency)
                   .returns(T.type_parameter(:Key))
          )
          .returns(T::Array[Dependabot::Dependency])
      end
      def deduplicate_dependencies_with_key(changes_by_dir, &_blk)
        seen_keys = T.let(Set.new, T::Set[T.type_parameter(:Key)])
        merged_dependencies = T.let([], T::Array[Dependabot::Dependency])

        changes_by_dir.each do |change|
          directory = change.job.source.directory || "."

          Array(change.updated_dependencies).each do |dep|
            key = yield(directory, dep)
            next if seen_keys.include?(key)

            seen_keys.add(key)
            @source_directory = directory
            merged_dependencies << dep
          end
        end

        merged_dependencies
      end

      sig do
        params(
          dependency_change: Dependabot::DependencyChange
        )
          .returns([T::Array[Dependabot::Dependency], T::Array[Dependabot::Dependency]])
      end
      def partition_dependencies(dependency_change)
        directory = dependency_change.job.source.directory || "."
        job = dependency_change.job
        has_security_fix = dependency_change.updated_dependencies.any? do |dep|
          pip_security_update?(dep, job) && security_fix?(dep, job) &&
            eligible_for_group?(dep, job: job, directory: directory)
        end

        eligible, filtered = dependency_change.updated_dependencies.partition do |dep|
          reason = selection_reason(dep, directory, job, has_security_fix: has_security_fix)
          annotate_dependency_selection(dep, reason)
          reason == :direct
        end
        [eligible, filtered]
      end

      sig do
        params(dep: Dependabot::Dependency, directory: String, job: Dependabot::Job, has_security_fix: T::Boolean)
          .returns(Symbol)
      end
      def selection_reason(dep, directory, job, has_security_fix:)
        return :not_in_group unless @group.contains?(dep)
        return :filtered_by_config if !has_security_fix && pip_security_update?(dep, job)

        companion = has_security_fix && security_update_companion?(dep, job)
        return :filtered_by_config unless allowed_by_config?(dep, job, security_companion: companion)
        return :belongs_to_more_specific_group if dependency_belongs_to_more_specific_group?(dep, directory)

        :direct
      end

      sig { params(dep: Dependabot::Dependency, directory: String).returns(T::Boolean) }
      def dependency_belongs_to_more_specific_group?(dep, directory)
        contains_checker = T.let(
          proc do |raw_group, raw_dependency, _raw_directory|
            group = T.cast(raw_group, Dependabot::DependencyGroup)
            dependency = T.cast(raw_dependency, Dependabot::Dependency)
            group.contains?(dependency)
          end,
          T.proc.params(
            group: Dependabot::DependencyGroup,
            dep: Dependabot::Dependency,
            directory: T.nilable(String)
          ).returns(T::Boolean)
        )

        update_type = update_type_for_dependency(dep)
        competing_groups = @snapshot.groups
        unless dep.previous_version
          competing_groups = @specificity_calculator.competing_groups_for(@group, competing_groups)
        end

        @specificity_calculator.dependency_belongs_to_more_specific_group?(
          @group, dep, competing_groups, contains_checker, directory, applies_to: @group.applies_to, update_type:
        )
      end

      sig { params(dep: Dependabot::Dependency, job: Dependabot::Job, security_companion: T::Boolean).returns(T::Boolean) }
      def allowed_by_config?(dep, job, security_companion: false)
        return false if job.ignore_conditions_for(dep).any?(Dependabot::Config::IgnoreCondition::ALL_VERSIONS)

        job.allowed_update?(
          dep,
          check_previous_version: !dep.previous_version.nil?,
          check_vulnerability: !security_companion
        )
      end

      sig { params(dep: Dependabot::Dependency, job: Dependabot::Job).returns(T::Boolean) }
      def pip_security_update?(dep, job)
        job.security_updates_only? && dep.package_manager == "pip"
      end

      sig { params(dep: Dependabot::Dependency, job: Dependabot::Job).returns(T::Boolean) }
      def security_update_companion?(dep, job)
        return false unless pip_security_update?(dep, job)

        installed_version = dep.previous_version || dep.version
        return false unless installed_version && version_class_for(dep)&.correct?(installed_version)

        job.security_advisories_for(dep).none? { |advisory| advisory.affects_version?(installed_version) }
      end

      sig { params(dep_name: String, pattern: String).returns(T::Boolean) }
      def dependency_matches_pattern?(dep_name, pattern)
        return true if pattern == dep_name
        return true if pattern.include?("*") && File.fnmatch(pattern, dep_name)

        false
      end

      sig { params(dep: Dependabot::Dependency, reason: Symbol).void }
      def annotate_dependency_selection(dep, reason)
        directory = @source_directory || "."

        DependencyAttribution.annotate_dependency(
          dep,
          source_group: @group.name,
          selection_reason: reason,
          directory: directory
        )
      end

      sig do
        params(
          file: Dependabot::DependencyFile,
          updated_deps: T::Array[Dependabot::Dependency]
        ).returns(T::Array[String])
      end
      def detect_file_dependency_drift(file, updated_deps)
        updated_dep_names = updated_deps.to_set(&:name)

        file_dependencies = @snapshot.dependencies.select do |dep|
          dep.requirements.any? { |req| req.file == file.name }
        end

        file_dependencies.filter_map do |dep|
          dep.name unless updated_dep_names.include?(dep.name)
        end
      end

      sig { params(dir_count: Integer, merged_count: Integer).void }
      def log_merge_stats(dir_count, merged_count)
        Dependabot.logger.info(
          "GroupDependencySelector merged #{dir_count} directory changes into #{merged_count} unique dependencies " \
          "[group=#{@group.name}, ecosystem=#{@snapshot.ecosystem}]"
        )
      end

      sig { params(directory: String, _original: Integer, _filtered: Integer, removed: Integer).void }
      def emit_filtering_metrics(directory, _original, _filtered, removed)
        Dependabot.logger.debug(
          "GroupDependencySelector filtered #{removed} dependencies " \
          "[group=#{@group.name}, ecosystem=#{@snapshot.ecosystem}, directory=#{directory}]"
        )
      end

      sig { params(directory: String, count: Integer).void }
      def emit_dependency_drift_metrics(directory, count)
        Dependabot.logger.debug(
          "GroupDependencySelector detected #{count} dependency drift items " \
          "[group=#{@group.name}, ecosystem=#{@snapshot.ecosystem}, directory=#{directory}]"
        )
      end

      sig { params(filtered_deps: T::Array[Dependabot::Dependency]).void }
      def log_filtered_dependencies(filtered_deps)
        grouped_deps = group_dependencies_by_reason(filtered_deps)

        not_in_group = T.must(grouped_deps[:not_in_group])
        filtered_by_config = T.must(grouped_deps[:filtered_by_config])
        belongs_to_more_specific_group = T.must(grouped_deps[:belongs_to_more_specific_group])
        other = T.must(grouped_deps[:other])

        log_dependency_group(not_in_group, "not in group") if not_in_group.any?
        log_dependency_group(filtered_by_config, "filtered by dependabot.yml config") if filtered_by_config.any?
        if belongs_to_more_specific_group.any?
          log_dependency_group(
            belongs_to_more_specific_group,
            "belongs to more specific group"
          )
        end
        log_dependency_group(other, "filtered (other reasons)") if other.any?
      end

      sig { params(filtered_deps: T::Array[Dependabot::Dependency]).returns(T::Hash[Symbol, T::Array[String]]) }
      def group_dependencies_by_reason(filtered_deps)
        grouped = T.let(
          {
            not_in_group: [],
            filtered_by_config: [],
            belongs_to_more_specific_group: [],
            other: []
          },
          T::Hash[Symbol, T::Array[String]]
        )

        filtered_deps.each do |dep|
          attribution = DependencyAttribution.get_attribution(dep)
          case attribution&.selection_reason
          when DependencyAttribution::SelectionReason::NOT_IN_GROUP
            grouped.fetch(:not_in_group) << dep.name
          when DependencyAttribution::SelectionReason::FILTERED_BY_CONFIG
            grouped.fetch(:filtered_by_config) << dep.name
          when DependencyAttribution::SelectionReason::BELONGS_TO_MORE_SPECIFIC_GROUP
            grouped.fetch(:belongs_to_more_specific_group) << dep.name
          else
            grouped.fetch(:other) << dep.name
          end
        end

        grouped
      end

      sig { params(dep_names: T::Array[String], reason: String).void }
      def log_dependency_group(dep_names, reason)
        names = dep_names.first(MAX_DEPENDENCIES_TO_LOG).join(", ")
        suffix = dep_names.length > MAX_DEPENDENCIES_TO_LOG ? " (showing first #{MAX_DEPENDENCIES_TO_LOG})" : ""

        Dependabot.logger.info(
          "Filtered dependencies #{reason}: #{names}#{suffix} " \
          "[group=#{@group.name}, ecosystem=#{@snapshot.ecosystem}, count=#{dep_names.length}]"
        )
      end

      sig { params(dependency_drift: T::Array[String]).void }
      def log_dependency_drift(dependency_drift)
        capped_drift = dependency_drift.first(MAX_DEPENDENCIES_TO_LOG)
        suffix = dependency_drift.length > MAX_DEPENDENCIES_TO_LOG ? " (showing first #{MAX_DEPENDENCIES_TO_LOG})" : ""

        Dependabot.logger.info(
          "Dependency drift detected: #{capped_drift.join(', ')}#{suffix} " \
          "[group=#{@group.name}, ecosystem=#{@snapshot.ecosystem}, dependency_drift_count=#{dependency_drift.length}]"
        )
      end
    end
  end
end
