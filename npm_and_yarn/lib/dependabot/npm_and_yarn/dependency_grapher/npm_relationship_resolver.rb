# typed: strong
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "dependabot/npm_and_yarn/dependency_grapher"
require "dependabot/npm_and_yarn/file_parser/json_lock"

module Dependabot
  module NpmAndYarn
    class DependencyGrapher < Dependabot::DependencyGraphers::Base
      class NpmRelationshipResolver
        extend T::Sig

        GraphEntries = T.type_alias { T::Hash[String, T.nilable(FileParser::JsonLock::Record)] }

        sig { params(lockfile: Dependabot::DependencyFile).void }
        def initialize(lockfile)
          @lockfile = lockfile
        end

        sig { returns(T::Hash[String, T::Array[String]]) }
        def relationships
          parsed = FileParser::JsonLock::Record.new(
            T.cast(JSON.parse(T.must(@lockfile.content)), Object),
            path: @lockfile.path,
            context: "lockfile"
          )
          packages = parsed.graph_entries("packages")

          # v3/v2 lockfiles use a flat "packages" section
          return build_v3_relationships(packages) unless packages.empty?

          # if packages isn't present, attempt a v1 fallback
          build_v1_relationships(parsed)
        end

        private

        sig { params(packages: GraphEntries).returns(T::Hash[String, T::Array[String]]) }
        def build_v3_relationships(packages)
          packages.each_with_object(T.let({}, T::Hash[String, T::Array[String]])) do |(path, details), rels|
            next if path.empty? # skip root package entry
            next unless details

            children = details.graph_dependency_names
            next if children.empty?

            next unless details.graph_version_present?

            resolved = resolve_v3_children(packages, path, children)
            next if resolved.empty?

            version = T.must(details.version)
            package_name = details.name || path.split("node_modules/").last.to_s
            key = "#{package_name}@#{version}"
            rels[key] ||= []
            T.must(rels[key]).concat(resolved).uniq!
          end
        end

        sig do
          params(
            packages: GraphEntries,
            parent_path: String,
            children: T::Array[String]
          ).returns(T::Array[String])
        end
        def resolve_v3_children(packages, parent_path, children)
          children.filter_map do |child_name|
            child_details = resolve_child(packages, parent_path, child_name)
            next unless child_details

            child_version = child_details.version
            next if child_version.nil? || child_version.empty?

            # Use the "name" field for aliased packages (real name vs path alias)
            real_name = child_details.name || child_name
            "#{real_name}@#{child_version}"
          end
        end

        # Walks up the node_modules tree to resolve a child dependency,
        # matching Node.js module resolution behavior.
        sig do
          params(
            packages: GraphEntries,
            parent_path: String,
            child_name: String
          ).returns(T.nilable(FileParser::JsonLock::Record))
        end
        def resolve_child(packages, parent_path, child_name)
          # First check directly nested under parent
          candidate = "#{parent_path}/node_modules/#{child_name}"
          return packages[candidate] if packages.key?(candidate)

          # Walk up the tree: strip trailing node_modules/pkg segments
          segments = parent_path.split("node_modules/")
          segments.pop # remove the current package segment

          while segments.any?
            candidate = "#{segments.join('node_modules/')}node_modules/#{child_name}"
            return packages[candidate] if packages.key?(candidate)

            segments.pop
          end

          # Top-level fallback
          packages["node_modules/#{child_name}"]
        end

        sig { params(parsed: FileParser::JsonLock::Record).returns(T::Hash[String, T::Array[String]]) }
        def build_v1_relationships(parsed)
          dependencies = parsed.graph_entries("dependencies")

          dependencies.each_with_object(T.let({}, T::Hash[String, T::Array[String]])) do |(name, details), rels|
            next unless details

            nested = details.graph_entries("dependencies")
            next if nested.empty?

            next unless details.graph_version_present?

            children = resolve_v1_children(nested)
            unless children.empty?
              version = T.must(details.version)
              rels["#{name}@#{version}"] = children
            end
            rels.merge!(build_v1_relationships(details))
          end
        end

        sig { params(nested: GraphEntries).returns(T::Array[String]) }
        def resolve_v1_children(nested)
          nested.filter_map do |child_name, child_details|
            next unless child_details

            child_version = child_details.version
            next if child_version.nil? || child_version.empty?

            "#{child_name}@#{child_version}"
          end
        end
      end
    end
  end
end
