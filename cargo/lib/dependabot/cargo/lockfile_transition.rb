# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "toml-rb"
require "dependabot/cargo/version"
require "dependabot/dependency"
require "dependabot/dependency_file"

module Dependabot
  module Cargo
    class LockfileTransition
      extend T::Sig

      Package = T.type_alias { T::Hash[String, Object] }
      PackageIdentity = T.type_alias { [String, String, T.nilable(String)] }

      sig { params(content: String).returns(T::Array[Package]) }
      def self.parse_packages(content)
        T.cast(TomlRB.parse(content).fetch("package", []), T::Array[Package])
      end

      sig { params(package: Package).returns(PackageIdentity) }
      def self.package_identity(package)
        [
          T.cast(package.fetch("name"), String),
          T.cast(package.fetch("version"), String),
          T.cast(package["source"], T.nilable(String))
        ]
      end

      sig { params(update: Dependency).returns(LockfileTransition) }
      def self.for_fallback(update)
        new(
          name: update.name,
          source: T.must(update.metadata_string(:cargo_package_source)),
          previous_version: T.must(update.previous_version),
          target_version: T.must(update.version)
        )
      end

      # A group runs a separate file updater for each member. A later member can
      # undo an earlier precise update, even though both commands succeeded.
      sig do
        params(
          updates: T::Array[Dependency],
          before_files: T::Array[DependencyFile],
          after_files: T::Array[DependencyFile]
        ).returns(T.nilable(Dependency))
      end
      def self.find_unapplied_fallback(updates:, before_files:, after_files:)
        fallbacks = updates.select { |update| update.metadata[:cargo_precise_fallback] == true }
        return if fallbacks.empty?

        before_content = lockfile_content(before_files)
        after_content = lockfile_content(after_files)
        # Without both lockfiles, no fallback can be verified.
        return fallbacks.first unless before_content && after_content

        before_packages = parse_packages(before_content)
        after_packages = parse_packages(after_content)
        plan = ConsumerUpgradePlan.new(updates, before_packages, after_packages)
        fallbacks.find do |update|
          verified_consumers = T.cast(update.metadata[:cargo_fallback_consumers], T::Set[PackageIdentity])

          !for_fallback(update).fallback_still_applied?(before_packages:, after_packages:, plan:, verified_consumers:)
        end
      end

      sig { params(name: String, source: String, previous_version: String, target_version: String).void }
      def initialize(name:, source:, previous_version:, target_version:)
        @name = name
        @source = source
        @previous_version = previous_version
        @target_version = target_version
      end

      # At least one consumer must drop its reference to the old line and gain a reference to the target line.
      sig do
        params(
          before_packages: T::Array[Package],
          after_packages: T::Array[Package],
          consumer_updates: T::Array[Dependency]
        ).returns(T::Boolean)
      end
      def applied?(before_packages:, after_packages:, consumer_updates: [])
        consumers_matching_transition(before_packages:, after_packages:, consumer_updates:).any?
      end

      # Match consumers exactly, except for transport-only Git rewrites and planned consumer upgrades.
      sig do
        params(
          before_packages: T::Array[Package],
          after_packages: T::Array[Package],
          consumer_updates: T::Array[Dependency]
        ).returns(T::Set[PackageIdentity])
      end
      def consumers_matching_transition(before_packages:, after_packages:, consumer_updates:)
        git_consumer_aliases = git_consumer_transport_aliases(before_packages, after_packages)

        locked_version_consumers_before = consumers_of(before_packages, @previous_version)
        locked_version_consumers_after = consumers_of(after_packages, @previous_version, aliases: git_consumer_aliases)
        locked_version_consumers_dropped = locked_version_consumers_before - locked_version_consumers_after

        target_version_consumers_before = consumers_of(before_packages, @target_version)
        target_version_consumers_after = consumers_of(after_packages, @target_version, aliases: git_consumer_aliases)
        target_version_consumers_added = target_version_consumers_after - target_version_consumers_before

        matched_consumers = locked_version_consumers_dropped & target_version_consumers_added
        return matched_consumers if consumer_updates.empty?
        return matched_consumers if locked_version_consumers_dropped.empty?

        # Planned consumer upgrades cannot add any matches if every new
        # target consumer is already accounted for.
        return matched_consumers if matched_consumers.size == target_version_consumers_added.size

        plan = ConsumerUpgradePlan.new(consumer_updates, before_packages, after_packages)
        plan.transitions.each do |previous_consumer, updated_consumer|
          next unless locked_version_consumers_dropped.include?(previous_consumer)

          matched_consumers << updated_consumer if target_version_consumers_added.include?(updated_consumer)
        end
        matched_consumers
      end

      # An earlier group member can change a consumer incidentally. Recheck the
      # consumers that actually switched, not the ones present at group start.
      sig do
        params(
          before_packages: T::Array[Package],
          after_packages: T::Array[Package],
          plan: ConsumerUpgradePlan,
          verified_consumers: T::Set[PackageIdentity]
        ).returns(T::Boolean)
      end
      def fallback_still_applied?(before_packages:, after_packages:, plan:, verified_consumers:)
        git_consumer_aliases = git_consumer_transport_aliases(before_packages, after_packages)

        locked_version_consumers_after = consumers_of(after_packages, @previous_version, aliases: git_consumer_aliases)
        consumers_to_check = verified_consumers - locked_version_consumers_after
        return false if consumers_to_check.empty?

        target_version_consumers_after = consumers_of(after_packages, @target_version, aliases: git_consumer_aliases)
        return true if consumers_to_check.intersect?(target_version_consumers_after)
        return false if target_version_consumers_after.empty?

        plan.transitions(verified_consumers).each do |previous_consumer, updated_consumer|
          return true if consumers_to_check.include?(previous_consumer) &&
                         target_version_consumers_after.include?(updated_consumer)
        end

        # A later group member may have upgraded the consumer indirectly.
        # Its replacement must retain the fallback without restoring the old version.
        consumers_to_check.any? do |consumer|
          replacement = plan.unplanned_upgrade_for(consumer)
          next false unless replacement

          target_version_consumers_after.include?(replacement) && !locked_version_consumers_after.include?(replacement)
        end
      end

      # Match planned consumer upgrades to changes in package identity between
      # lockfiles. Compute these transitions lazily and reuse them across fallbacks
      # that share the same lockfile pair.
      class ConsumerUpgradePlan
        extend T::Sig

        Transition = T.type_alias { [PackageIdentity, PackageIdentity] }
        PackageIdentityIndex = T.type_alias { T::Hash[[String, String], T::Array[PackageIdentity]] }
        Replacements = T.type_alias { T::Hash[PackageIdentity, PackageIdentity] }

        sig do
          params(updates: T::Array[Dependency], before_packages: T::Array[Package], after_packages: T::Array[Package]).void
        end
        def initialize(updates, before_packages, after_packages)
          @updates = updates
          @before_packages = before_packages
          @after_packages = after_packages
        end

        sig { params(verified_consumers: T::Set[PackageIdentity]).returns(T::Array[Transition]) }
        def transitions(verified_consumers = Set.new)
          # Consumers introduced after the group started are evidence for this fallback only.
          # Caching these transitions would let them influence validation of other fallbacks.
          unless verified_consumers.subset?(before_identities)
            return build_transitions(before_identities | verified_consumers)
          end

          @transitions ||= T.let(build_transitions(before_identities), T.nilable(T::Array[Transition]))
        end

        # A later group member can upgrade a transitive consumer without requesting it by name.
        # Only infer a replacement for a previously verified edge, never during the initial probe.
        sig { params(consumer: PackageIdentity).returns(T.nilable(PackageIdentity)) }
        def unplanned_upgrade_for(consumer)
          _, version, source = consumer

          # Git dependencies are identified by revision and path dependencies lack
          # a registry source, so version changes alone cannot establish an upgrade.
          return unless source&.start_with?("registry+", "sparse+")

          @replacements ||= T.let(unplanned_replacements, T.nilable(Replacements))
          replacement = @replacements[consumer]
          return unless replacement && replacement.last == source
          return unless Version.new(replacement[1]) > Version.new(version)

          replacement
        end

        private

        # For crates outside the group, pair a disappearing package with a newly added
        # package of the same name. If bridge 1.0.0 disappears but bridge 2.0.0 was already
        # locked, we cannot tell whether 2.0.0 replaced 1.0.0 or simply stayed in use.
        sig { returns(Replacements) }
        def unplanned_replacements
          planned_names = @updates.to_set(&:name)
          removed_by_name = (before_identities - after_identities).group_by(&:first)
          added_by_name = (after_identities - before_identities).group_by(&:first)

          replacements = T.let({}, Replacements)
          removed_by_name.each do |name, removed_packages|
            next if planned_names.include?(name)

            # A split or merge leaves more than one possible pairing.
            added_packages = added_by_name[name]
            next unless removed_packages.one? && added_packages&.one?

            replacements[removed_packages.fetch(0)] = added_packages.fetch(0)
          end
          replacements
        end

        sig { returns(T::Set[PackageIdentity]) }
        def before_identities
          @before_identities ||= T.let(
            @before_packages.to_set { |package| LockfileTransition.package_identity(package) },
            T.nilable(T::Set[PackageIdentity])
          )
        end

        sig { returns(T::Set[PackageIdentity]) }
        def after_identities
          @after_identities ||= T.let(
            @after_packages.to_set { |package| LockfileTransition.package_identity(package) },
            T.nilable(T::Set[PackageIdentity])
          )
        end

        # A compatibility release can depend on a newer major of the same crate.
        # When both lines change, each previous and target identity must appear in
        # exactly one transition to identify which consumer switched to the fallback.
        sig { params(identities: T::Set[PackageIdentity]).returns(T::Array[Transition]) }
        def build_transitions(identities)
          identity_index = identities.group_by { |name, version, _| [name, version] }
          transitions = @updates.filter_map { |update| build_transition(update, identity_index) }
          previous_counts = transitions.map(&:first).tally
          target_counts = transitions.map(&:last).tally

          transitions.select { |previous, target| previous_counts[previous] == 1 && target_counts[target] == 1 }
        end

        # The previous consumer must disappear from the updated lockfile, and its
        # replacement must not already exist in the original lockfile. Otherwise,
        # the replacement could belong to a different consumer.
        sig { params(update: Dependency, identity_index: PackageIdentityIndex).returns(T.nilable(Transition)) }
        def build_transition(update, identity_index)
          planned_version = update.version
          return unless planned_version && update.previous_version != planned_version

          previous = previous_consumer(update, identity_index)
          return unless previous
          return if after_identities.include?(previous)

          name, _, source = previous
          target = [name, planned_version, source]
          return if identity_index.fetch([name, planned_version], []).include?(target)
          return unless after_identities.include?(target)

          [previous, target]
        end

        # Without an explicit source, the name and version must uniquely identify
        # the previous consumer.
        sig { params(update: Dependency, identity_index: PackageIdentityIndex).returns(T.nilable(PackageIdentity)) }
        def previous_consumer(update, identity_index)
          previous_version = update.previous_version
          return unless previous_version

          matches = identity_index.fetch([update.name, previous_version], [])
          expected_source = update.metadata_string(:cargo_package_source)
          return matches.find { |_, _, source| source == expected_source } if expected_source

          matches.first if matches.one?
        end
      end

      private

      sig { params(files: T::Array[DependencyFile]).returns(T.nilable(String)) }
      def self.lockfile_content(files)
        files.find { |file| file.name == "Cargo.lock" && !file.deleted? }&.content
      end
      private_class_method :lockfile_content

      sig do
        params(
          packages: T::Array[Package], version: String, aliases: T::Hash[PackageIdentity, PackageIdentity]
        ).returns(T::Set[PackageIdentity])
      end
      def consumers_of(packages, version, aliases: {})
        references = unambiguous_dependency_references(packages, version)
        return Set.new if references.empty?

        packages.filter_map do |package|
          dependencies = T.cast(package.fetch("dependencies", []), T::Array[String])
          next unless dependencies.intersect?(references)

          identity = self.class.package_identity(package)
          aliases.fetch(identity, identity)
        end.to_set
      end

      # Match an original SSH consumer to its rewritten HTTPS consumer. If either lockfile
      # has multiple consumers for the same HTTPS comparison key, the rewrite is ambiguous.
      sig do
        params(before_packages: T::Array[Package], after_packages: T::Array[Package])
          .returns(T::Hash[PackageIdentity, PackageIdentity])
      end
      def git_consumer_transport_aliases(before_packages, after_packages)
        before_groups = group_git_consumers(before_packages)
        after_groups = group_git_consumers(after_packages)
        aliases = T.let({}, T::Hash[PackageIdentity, PackageIdentity])

        before_groups.each do |key, before_matches|
          after_matches = after_groups[key]
          next unless after_matches

          next unless before_matches.one? && after_matches.one?

          ssh_identity = before_matches.fetch(0)
          https_identity = after_matches.fetch(0)
          next unless ssh_identity.last&.start_with?("git+ssh://git@")
          next unless https_identity.last&.start_with?("git+https://")

          aliases[https_identity] = ssh_identity
        end

        aliases
      end

      # Cargo lowercases HTTPS hostnames. Group by that form, but keep the original
      # identities in each group so an ambiguous match can be rejected.
      # Only distinct original identities count toward ambiguity.
      sig do
        params(packages: T::Array[Package]).returns(T::Hash[PackageIdentity, T::Array[PackageIdentity]])
      end
      def group_git_consumers(packages)
        seen = T.let(Set.new, T::Set[PackageIdentity])
        groups = T.let({}, T::Hash[PackageIdentity, T::Array[PackageIdentity]])

        packages.each do |package|
          source = package["source"]
          next unless source.is_a?(String)
          next unless source.start_with?("git+ssh://git@", "git+https://") && source.include?("#")

          identity = self.class.package_identity(package)
          next unless seen.add?(identity)

          https_source = source.sub(%r{\Agit\+ssh://git@}, "git+https://")
          comparison_source = https_source.sub(%r{\Agit\+https://(?:\[[^\]]+\]|[^:/?#@\[\]]+)(?=[:/?#])}, &:downcase)
          name, version, = identity
          (groups[[name, version, comparison_source]] ||= []) << identity
        end

        groups
      end

      # Return the strings in a consumer's `dependencies` array that identify this version and source.
      # Cargo writes `name`, `name version`, or `name version (source)`, adding qualifiers only
      # when the shorter form could refer to more than one package in this lockfile.
      sig { params(packages: T::Array[Package], version: String).returns(T::Array[String]) }
      def unambiguous_dependency_references(packages, version)
        packages_with_name = packages.select { |package| @name == package["name"] }
        packages_at_version = packages_with_name.select { |package| version == package["version"] }
        return [] unless packages_at_version.one? { |package| @source == package["source"] }

        references = ["#{@name} #{version} (#{@source})"]
        references << "#{@name} #{version}" if packages_at_version.one?
        references << @name if packages_with_name.one?
        references
      end
    end
  end
end
