# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/job/definition"

module Dependabot
  class Job
    class Input < T::Struct
      extend T::Sig

      const :fetch_definition, Definition
      const :credential_metadata, T.nilable(Object)
      const :root_credentials, T.nilable(Object)
      const :root_credentials_present, T::Boolean

      sig { returns(T::Array[Dependabot::Credential]) }
      def update_credentials
        metadata_credentials
      end

      sig { returns(T::Array[Dependabot::Credential]) }
      def fetch_credentials
        return metadata_credentials unless root_credentials_present

        Definition.credentials_from(root_credentials)
      end

      private

      # Fetching can use root credentials even if the update metadata is malformed.
      sig { returns(T::Array[Dependabot::Credential]) }
      def metadata_credentials
        @metadata_credentials ||= T.let(
          Definition.credentials_from(credential_metadata || []),
          T.nilable(T::Array[Dependabot::Credential])
        )
      end
    end
  end
end
