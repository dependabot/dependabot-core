# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/npm_and_yarn/file_parser/yarn_lock"

module Dependabot
  module NpmAndYarn
    class DependencyGrapher < Dependabot::DependencyGraphers::Base
      class YarnRelationshipResolver
        extend T::Sig

        sig { params(lockfile: Dependabot::DependencyFile).void }
        def initialize(lockfile)
          @lockfile = lockfile
        end

        sig { returns(T::Hash[String, T::Array[String]]) }
        def relationships
          parsed = FileParser::YarnLock.new(@lockfile).parsed

          parsed.each_with_object({}) do |(req, details), rels|
            version = details.version
            children = details.dependencies

            next if children.empty?

            resolved_children = resolve_children(children, parsed)

            parent_names_for(req).each do |parent_name|
              key = "#{parent_name}@#{version}"
              rels[key] ||= []
              rels[key].concat(resolved_children).uniq!
            end
          end
        end

        private

        sig { params(req: String).returns(T::Array[String]) }
        def parent_names_for(req)
          req.split(", ").filter_map { |descriptor| package_name_for(descriptor) }.uniq
        end

        sig { params(descriptor: String).returns(T.nilable(String)) }
        def package_name_for(descriptor)
          if descriptor.match?(/@npm:(.+@(?!npm))/)
            extract_real_name_from_yarn_alias(descriptor)
          else
            descriptor.split(/(?<=\w)\@/).first
          end
        end

        sig { params(descriptor: String).returns(T.nilable(String)) }
        def extract_real_name_from_yarn_alias(descriptor)
          match = descriptor.match(/@npm:(.+)$/)
          return nil unless match

          rest = T.must(match[1])
          if rest.start_with?("@")
            second_at = rest.index("@", 1)
            second_at ? rest[0...second_at] : rest
          else
            at_index = rest.index("@")
            at_index ? rest[0...at_index] : rest
          end
        end

        sig do
          params(children: T::Hash[String, String], parsed: T::Hash[String, FileParser::YarnLock::Record])
            .returns(T::Array[String])
        end
        def resolve_children(children, parsed)
          children.filter_map do |child_name, child_req|
            version = resolve_child_version(child_name, child_req, parsed)
            next unless version

            resolved_name = package_name_for("#{child_name}@#{child_req}") || child_name
            "#{resolved_name}@#{version}"
          end
        end

        sig do
          params(child_name: String, child_req: String, parsed: T::Hash[String, FileParser::YarnLock::Record])
            .returns(T.nilable(String))
        end
        def resolve_child_version(child_name, child_req, parsed)
          # Try exact key first
          child_entry = parsed["#{child_name}@#{child_req}"]
          return child_entry.version if child_entry&.version

          # Yarn groups multiple requirements into single keys like "foo@^1.0.0, foo@^1.2.0"
          target_req = "#{child_name}@#{child_req}"
          grouped_match = parsed.find { |k, _| k.split(", ").include?(target_req) }
          grouped_version = grouped_match&.last&.version
          return grouped_version if grouped_version

          # Fallback: find by name only if there's exactly one candidate
          candidates = parsed.select { |k, _| k.split(/(?<=\w)\@/).first == child_name }
          candidate = candidates.first
          candidate.last.version if candidates.size == 1 && candidate
        end
      end
    end
  end
end
