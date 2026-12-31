# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "toml-rb"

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
          after_packages: T::Array[Package]
        ).returns(T::Boolean)
      end
      def applied?(before_packages:, after_packages:)
        consumers_matching_transition(before_packages:, after_packages:).any?
      end

      # Match consumers by name, version and source, allowing a transport-only rewrite of the same Git revision.
      sig do
        params(
          before_packages: T::Array[Package],
          after_packages: T::Array[Package]
        ).returns(T::Set[PackageIdentity])
      end
      def consumers_matching_transition(before_packages:, after_packages:)
        git_consumer_aliases = git_consumer_transport_aliases(before_packages, after_packages)

        locked_version_consumers_before = consumers_of(before_packages, @previous_version)
        locked_version_consumers_after = consumers_of(after_packages, @previous_version, aliases: git_consumer_aliases)
        locked_version_consumers_dropped = locked_version_consumers_before - locked_version_consumers_after

        target_version_consumers_before = consumers_of(before_packages, @target_version)
        target_version_consumers_after = consumers_of(after_packages, @target_version, aliases: git_consumer_aliases)
        target_version_consumers_added = target_version_consumers_after - target_version_consumers_before

        locked_version_consumers_dropped & target_version_consumers_added
      end

      private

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
