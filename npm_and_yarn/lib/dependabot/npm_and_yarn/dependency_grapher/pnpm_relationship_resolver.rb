# typed: strict
# frozen_string_literal: true

require "yaml"
require "sorbet-runtime"

module Dependabot
  module NpmAndYarn
    class DependencyGrapher < Dependabot::DependencyGraphers::Base
      class PnpmRelationshipResolver
        extend T::Sig

        sig { params(lockfile: Dependabot::DependencyFile).void }
        def initialize(lockfile)
          @lockfile = lockfile
        end

        sig { returns(T::Hash[String, T::Array[String]]) }
        def relationships
          # pnpm 11+ can write pnpm-lock.yaml as a two-document YAML stream: an
          # env document (pnpm's own binaries, with its own "packages" and
          # "snapshots" sections) precedes the project document. The project
          # graph is always the last document in the stream.
          parsed = YAML.safe_load_stream(T.must(@lockfile.content)).last || {}

          # v9+ uses "snapshots" for resolved dependency details; v6 uses "packages"
          entries = parsed.fetch("snapshots", nil) || parsed.fetch("packages", {})

          entries.each_with_object({}) do |(key, details), rels|
            next unless details.is_a?(Hash)

            # Keys are "/name@version" (v6) or "name@version" (v9)
            name_version = key.sub(%r{^/}, "")
            children = children_for(details, entries)

            next if children.empty?

            # Strip any pnpm suffix metadata (e.g., parenthesized peer dep info)
            name_version = name_version.sub(/\(.*\)$/, "")

            # pnpm dependencies are already resolved: {"name": "version"}
            # Strip any peer metadata suffixes like "7.49.0(react@18.2.0)"
            resolved_children = children.filter_map do |child_name, child_version|
              resolve_child(child_name, child_version, entries)
            end

            rels[name_version] ||= []
            rels[name_version].concat(resolved_children).uniq!
          end
        end

        private

        sig do
          params(child_name: Object, child_version: Object, entries: T::Hash[Object, Object])
            .returns(T.nilable(String))
        end
        def resolve_child(child_name, child_version, entries)
          raw_version = child_version.to_s
          clean_version = raw_version.sub(/\(.*\)$/, "")
          return nil if clean_version.empty?

          return clean_version.sub(%r{^/}, "") if entries.key?(raw_version)

          "#{child_name}@#{clean_version}"
        end

        sig do
          params(details: T::Hash[Object, Object], entries: T::Hash[Object, Object])
            .returns(T::Hash[Object, Object])
        end
        def children_for(details, entries)
          deps = details["dependencies"]
          merged = deps.is_a?(Hash) ? deps.dup : {}

          optional = details["optionalDependencies"]
          return merged unless optional.is_a?(Hash)

          optional.each do |child_name, child_version|
            merged[child_name] = child_version if entry_present?(child_name, child_version, entries)
          end
          merged
        end

        sig do
          params(child_name: Object, child_version: Object, entries: T::Hash[Object, Object])
            .returns(T::Boolean)
        end
        def entry_present?(child_name, child_version, entries)
          raw = child_version.to_s
          entries.key?("#{child_name}@#{raw}") ||
            entries.key?("/#{child_name}@#{raw}") ||
            entries.key?(raw)
        end
      end
    end
  end
end
