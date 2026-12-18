# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/bundler/update_checker"
require "dependabot/shared_helpers"

module Dependabot
  module Bundler
    class UpdateChecker < Dependabot::UpdateCheckers::Base
      module HelperRecords
        extend T::Sig

        class InvalidResult < SharedHelpers::HelperSubprocessFailed; end

        sig { params(result: Object).returns(T::Array[T::Hash[String, String]]) }
        def self.git_specs(result)
          invalid!(" must be an array") unless result.is_a?(Array)

          fields = %w(uri auth_uri)
          result.each_with_index.map do |raw, index|
            entry = T.cast(raw, Object)
            invalid!("[#{index}] must be an object") unless entry.is_a?(Hash)

            fields.to_h do |field|
              value = T.cast(entry[field], Object)
              invalid!("[#{index}].#{field} must be a string") unless value.is_a?(String)

              [field, value]
            end
          end
        end

        sig { params(message: String).returns(T.noreturn) }
        def self.invalid!(message)
          raise InvalidResult.new(
            message: "git_specs result#{message}",
            error_class: "TypeError",
            error_context: { function: "git_specs", fingerprint: "git_specs" }
          ),
                cause: nil
        end
        private_class_method :invalid!
      end
    end
  end
end
