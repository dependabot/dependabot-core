# typed: strict
# frozen_string_literal: true

require "pathname"
require "sorbet-runtime"

require "dependabot/dependency_file"

module Dependabot
  module Python
    class RequirementsIncludeGraph
      extend T::Sig

      INCLUDE = /
        \A[ \t]*(?<option>-c|-r|--constraint|--requirement)(?:[ \t]+|=)
        (?:"(?<double>[^"]+)"|'(?<single>[^']+)'|(?<plain>[^ \t\r\n'"]+))
      /x

      sig { params(files: T::Array[Dependabot::DependencyFile]).void }
      def initialize(files)
        @includes = T.let({}, T::Hash[String, T::Array[String]])
        @constraints = T.let({}, T::Hash[String, T::Array[String]])
        @parents = T.let({}, T::Hash[String, T::Array[String]])
        files.each { |file| index_file(file) }
      end

      sig { params(paths: T::Array[String]).returns(T::Set[String]) }
      def constraint_paths_from(paths)
        included_constraints = reachable(paths, @includes).flat_map { |path| @constraints.fetch(path, []) }
        reachable(included_constraints, @includes)
      end

      sig { params(paths: T::Array[String]).returns(T::Set[String]) }
      def constraints_in_scope(paths)
        consumers = reachable(paths, @parents)
        consumers | reachable(paths, @includes) | constraint_paths_from(consumers.to_a)
      end

      sig { returns(T::Set[String]) }
      def constraint_paths
        @constraint_paths ||= T.let(reachable(@constraints.values.flatten, @includes), T.nilable(T::Set[String]))
      end

      private

      sig { params(file: Dependabot::DependencyFile).void }
      def index_file(file)
        name = Pathname.new(file.name).cleanpath.to_s
        references(file).each do |option, target|
          (@includes[name] ||= []) << target
          (@parents[target] ||= []) << name
          (@constraints[name] ||= []) << target if option == "-c" || option == "--constraint"
        end
      end

      sig { params(file: Dependabot::DependencyFile).returns(T::Array[[String, String]]) }
      def references(file)
        file.content.to_s.each_line.filter_map do |line|
          match = INCLUDE.match(line)
          next unless match

          path = T.must(match[:double] || match[:single] || match[:plain])
          next if path.match?(%r{\A[a-z][a-z0-9+.-]*://}i)

          target = Pathname.new(path)
          target = Pathname.new(File.dirname(file.name)).join(target) unless target.absolute?
          [T.must(match[:option]), target.cleanpath.to_s]
        end
      end

      sig { params(paths: T::Array[String], edges: T::Hash[String, T::Array[String]]).returns(T::Set[String]) }
      def reachable(paths, edges)
        pending = paths.dup
        visited = T.let(Set.new, T::Set[String])
        while (path = pending.pop)
          pending.concat(edges.fetch(path, [])) if visited.add?(path)
        end
        visited
      end
    end
  end
end
