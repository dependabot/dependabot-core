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
          records(result, "git_specs", %w(uri auth_uri))
        end

        sig { params(result: Object).returns(T::Array[Dependabot::UpdateCheckers::Conflict]) }
        def self.conflicting_dependencies(result)
          records(result, "conflicting_dependencies", %w(name version requirement explanation))
        end

        sig do
          params(result: Object, function: String, fields: T::Array[String])
            .returns(T::Array[T::Hash[String, String]])
        end
        def self.records(result, function, fields)
          invalid!(function, " must be an array") unless result.is_a?(Array)

          result.each_with_index.map do |raw, index|
            entry = T.cast(raw, Object)
            invalid!(function, "[#{index}] must be an object") unless entry.is_a?(Hash)

            fields.to_h do |field|
              value = T.cast(entry[field], Object)
              invalid!(function, "[#{index}].#{field} must be a string") unless value.is_a?(String)

              [field, value]
            end
          end
        end
        private_class_method :records

        sig { params(function: String, message: String).returns(T.noreturn) }
        def self.invalid!(function, message)
          raise InvalidResult.new(
            message: "#{function} result#{message}",
            error_class: "TypeError",
            error_context: { function: function, fingerprint: function }
          ),
                cause: nil
        end
        private_class_method :invalid!
      end
    end
  end
end
