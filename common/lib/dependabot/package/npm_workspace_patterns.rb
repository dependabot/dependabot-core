# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

module Dependabot
  module Package
    module NpmWorkspacePatterns
      extend T::Sig

      sig { params(value: Object, context: String).returns(T::Array[String]) }
      def self.parse(value, context:)
        case value
        when Hash
          %w(packages nohoist).flat_map do |field|
            flatten_patterns(T.cast(value[field], Object), "#{context}.#{field}", [])
          end
        when Array
          value.each_with_index.map do |pattern, index|
            string(T.cast(pattern, Object), "#{context}[#{index}]")
          end
        else
          []
        end
      end

      sig { params(value: Object, context: String, parents: T::Array[Integer]).returns(T::Array[String]) }
      private_class_method def self.flatten_patterns(value, context, parents)
        return [] if value.nil?
        return [string(value, context)] unless value.is_a?(Array)

        # YAML aliases can refer back to an enclosing array.
        raise TypeError, "#{context} contains a recursive array" if parents.include?(value.object_id)

        ancestors = parents + [value.object_id]
        value.each_with_index.flat_map do |pattern, index|
          flatten_patterns(T.cast(pattern, Object), "#{context}[#{index}]", ancestors)
        end
      end

      sig { params(value: Object, context: String).returns(String) }
      private_class_method def self.string(value, context)
        raise TypeError, "#{context} must be a string" unless value.is_a?(String)

        value
      end
    end
  end
end
