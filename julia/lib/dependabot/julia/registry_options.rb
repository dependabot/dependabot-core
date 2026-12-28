# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

module Dependabot
  module Julia
    module RegistryOptions
      extend T::Sig

      sig { params(registries: T.anything).returns(T::Array[T::Hash[Symbol, String]]) }
      def self.parse(registries)
        entries = case registries
                  when nil then return []
                  when Hash then T.cast(registries[:julia], Object)
                  else raise TypeError, "registries must be a hash"
                  end
        return [] if entries.nil?
        raise TypeError, "registries.julia must be an array" unless entries.is_a?(Array)

        entries.each_with_index.map { |entry, index| parse_entry(T.cast(entry, Object), index) }
      end

      sig { params(entry: Object, index: Integer).returns(T::Hash[Symbol, String]) }
      private_class_method def self.parse_entry(entry, index)
        path = "registries.julia[#{index}]"
        raise TypeError, "#{path} must be a hash" unless entry.is_a?(Hash)

        result = T.let({}, T::Hash[Symbol, String])
        entry.each do |raw_key, raw_value|
          key = T.cast(raw_key, Object)
          value = T.cast(raw_value, Object)
          raise TypeError, "#{path} keys must be strings or symbols" unless key.is_a?(String) || key.is_a?(Symbol)
          raise TypeError, "#{path}.#{key} must be a string" unless value.is_a?(String)

          result[key.to_sym] = value
        end
        result
      end
    end
  end
end
