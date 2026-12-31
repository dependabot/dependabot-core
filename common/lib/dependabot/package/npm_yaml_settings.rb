# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/errors"

module Dependabot
  module Package
    class NpmYamlSettings
      extend T::Sig

      sig { params(data: Object, path: String).void }
      def initialize(data, path)
        data = {} if data.nil?
        raise DependencyFileNotParseable.new(path, "Expected a YAML mapping.") unless data.is_a?(Hash)

        @data = T.let(data, T::Hash[Object, Object])
        @path = path
      end

      sig { params(key: String, default: String).returns(String) }
      def string(key, default:)
        value = @data.fetch(key, default)
        raise DependencyFileNotParseable.new(@path, "#{key} must be a string") unless value.is_a?(String)

        value
      end

      sig { params(key: String).returns(T.nilable(T.any(Integer, Float))) }
      def release_age(key)
        return unless @data.key?(key)

        value = @data[key].to_s.strip
        value.match?(/\A\d+\z/) ? value.to_i : Float::INFINITY
      end

      sig { returns(T::Array[String]) }
      def pnpm_release_age_exclusions
        exclusions = @data.fetch("minimumReleaseAgeExclude", [])
        return exclusions if exclusions.is_a?(Array) && exclusions.all?(String)

        raise MisconfiguredTooling.new("pnpm", "minimumReleaseAgeExclude must be an array of strings.")
      end
    end
  end
end
