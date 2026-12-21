# typed: strong
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "dependabot/logger"
require "dependabot/python/name_normaliser"

module Dependabot
  module Python
    module PipenvGraph
      extend T::Sig

      sig { params(output: String).returns(T::Hash[String, T::Array[String]]) }
      def self.parse(output)
        graph = T.cast(JSON.parse(output), Object)
        unless graph.is_a?(Array)
          Dependabot.logger.warn("Unexpected output from 'pipenv graph --json': expected a JSON array")
          return {}
        end

        relationships = T.let({}, T::Hash[String, T::Array[String]])
        graph.each do |item|
          entry = T.cast(item, Object)
          next unless entry.is_a?(Hash)

          parent = package_name(T.cast(entry["package"], Object))
          next unless parent

          relationships[parent] = child_names(T.cast(entry["dependencies"], Object))
        end
        relationships
      rescue JSON::ParserError
        Dependabot.logger.warn("Unexpected output from 'pipenv graph --json': could not parse as JSON")
        {}
      end

      sig { params(children: Object).returns(T::Array[String]) }
      private_class_method def self.child_names(children)
        return [] unless children.is_a?(Array)

        children.filter_map { |child| package_name(T.cast(child, Object)) }
      end

      sig { params(package: Object).returns(T.nilable(String)) }
      private_class_method def self.package_name(package)
        return unless package.is_a?(Hash)

        name = T.cast(package["package_name"], Object)
        NameNormaliser.normalise(name) if name.is_a?(String)
      end
    end
  end
end
