# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/shared_helpers"

module Dependabot
  module Python
    class DependencyHashes
      extend T::Sig

      sig { params(result: Object).returns(T::Array[String]) }
      def self.from_helper_result(result)
        invalid!("must be an array") unless result.is_a?(Array)

        result.each_with_index.map do |raw_entry, index|
          entry = T.cast(raw_entry, Object)
          invalid!("[#{index}] must be an object") unless entry.is_a?(Hash)

          hash = T.cast(entry["hash"], Object)
          invalid!("[#{index}].hash must be a string") unless hash.is_a?(String)
          invalid!("[#{index}].hash must be a non-empty hexadecimal string") unless hash.match?(/\A[0-9a-f]+\z/i)

          hash
        end
      end

      sig { params(message: String).returns(T.noreturn) }
      def self.invalid!(message)
        raise SharedHelpers::HelperSubprocessFailed.new(
          message: "get_dependency_hash result #{message}",
          error_class: "TypeError",
          error_context: { function: "get_dependency_hash", fingerprint: "get_dependency_hash" }
        )
      end
      private_class_method :invalid!
    end
  end
end
