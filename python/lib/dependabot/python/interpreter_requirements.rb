# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/dependency_file"
require "dependabot/python/requirement"

module Dependabot
  module Python
    module InterpreterRequirements
      extend T::Sig
      extend T::Helpers

      abstract!

      sig { abstract.returns(T::Array[Dependabot::DependencyFile]) }
      def dependency_files; end

      sig { abstract.returns(T::Array[String]) }
      def user_specified_requirements; end

      sig { returns(T::Array[Requirement]) }
      def imputed_requirements
        requirement_files.flat_map do |file|
          T.must(file.content).each_line.filter_map do |line|
            next unless line.include?(";")

            marker = line[/python_version(.*?["'].*?['"])/, 1]
            Requirement.new(marker.delete("'\"")) if marker
          rescue Gem::Requirement::BadRequirementError
            nil
          end
        end
      end

      private

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      def requirement_files
        dependency_files.select { |file| file.name.end_with?(".txt") }
      end
    end
  end
end
