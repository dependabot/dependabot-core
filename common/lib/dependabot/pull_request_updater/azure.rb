# typed: strong
# frozen_string_literal: true

require "securerandom"
require "sorbet-runtime"

require "dependabot/clients/azure"

module Dependabot
  class PullRequestUpdater
    class Azure
      extend T::Sig

      class PullRequestUpdateFailed < Dependabot::DependabotError; end

      class SourceCommit < T::ImmutableStruct
        const :id, String
        const :message, String
      end

      class RefUpdateOutcome < T::ImmutableStruct
        const :success, T::Boolean
        const :message, T.nilable(String)
      end

      private_constant :SourceCommit, :RefUpdateOutcome

      OBJECT_ID_FOR_BRANCH_DELETE = "0000000000000000000000000000000000000000"

      sig { returns(Dependabot::Source) }
      attr_reader :source

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      attr_reader :files

      sig { returns(String) }
      attr_reader :base_commit

      sig { returns(String) }
      attr_reader :old_commit

      sig { returns(T::Array[Dependabot::Credential]) }
      attr_reader :credentials

      sig { returns(Integer) }
      attr_reader :pull_request_number

      sig { returns(T.nilable(T::Hash[Symbol, String])) }
      attr_reader :author_details

      sig do
        params(
          source: Dependabot::Source,
          files: T::Array[Dependabot::DependencyFile],
          base_commit: String,
          old_commit: String,
          credentials: T::Array[Dependabot::Credential],
          pull_request_number: Integer,
          author_details: T.nilable(T::Hash[Symbol, String])
        )
          .void
      end
      def initialize(
        source:,
        files:,
        base_commit:,
        old_commit:,
        credentials:,
        pull_request_number:,
        author_details: nil
      )
        @source = source
        @files = files
        @base_commit = base_commit
        @old_commit = old_commit
        @credentials = credentials
        @pull_request_number = pull_request_number
        @author_details = author_details
      end

      sig { returns(NilClass) }
      def update
        return unless pull_request_exists? && source_branch_exists?

        update_source_branch
      end

      private

      sig { returns(Dependabot::Clients::Azure) }
      def azure_client_for_source
        @azure_client_for_source ||=
          T.let(
            Dependabot::Clients::Azure.for_source(
              source: source,
              credentials: credentials
            ),
            T.nilable(Dependabot::Clients::Azure)
          )
      end

      sig { returns(T::Boolean) }
      def pull_request_exists?
        source_branch_name
        true
      rescue Dependabot::Clients::Azure::NotFound
        false
      end

      sig { returns(T::Boolean) }
      def source_branch_exists?
        azure_client_for_source.branch(source_branch_name)
        true
      rescue Dependabot::Clients::Azure::NotFound
        false
      end

      # Currently the PR diff in ADO shows difference in commits instead of actual diff in files.
      # This workaround puts the target branch commit history on the source branch along with the file changes.
      sig { returns(NilClass) }
      def update_source_branch
        # 1) Push the file changes to a newly created temporary branch (from base commit)
        new_commit = create_temp_branch
        # 2) Update PR source branch to point to the temp branch head commit.
        response = update_branch(source_branch_name, old_source_branch_commit, new_commit)
        # 3) Delete temp branch
        update_branch(temp_branch_name, new_commit, OBJECT_ID_FOR_BRANCH_DELETE)

        outcome = ref_update_outcome(response)
        return if outcome.success

        raise PullRequestUpdateFailed, outcome.message
      end

      sig { returns(String) }
      def source_branch_name
        @source_branch_name ||= T.let(
          object_string(
            azure_client_for_source.pull_request(pull_request_number.to_s),
            "sourceRefName",
            "pull request"
          ).gsub("refs/heads/", ""),
          T.nilable(String)
        )
      end

      sig { returns(String) }
      def create_temp_branch
        author = author_details&.slice(:name, :email, :date)
        author = nil unless author&.any?

        response = azure_client_for_source.create_commit(
          temp_branch_name,
          base_commit,
          commit_message,
          files,
          author
        )

        created_commit_id(response.body)
      end

      sig { params(body: String).returns(String) }
      def created_commit_id(body)
        root = T.cast(JSON.parse(body), Object)
        raise PullRequestUpdateFailed, "created commit response must be an object" unless root.is_a?(Hash)

        ref_updates = object_array(T.let(root, Dependabot::Clients::Azure::JsonObject), "refUpdates", "created commit")
        ref_update = ref_updates.first
        raise PullRequestUpdateFailed, "created commit refUpdates must contain at least one object" unless ref_update

        object_string(ref_update, "newObjectId", "created commit")
      rescue JSON::ParserError
        raise PullRequestUpdateFailed, "created commit response must be valid JSON"
      end

      sig { returns(String) }
      def temp_branch_name
        @temp_branch_name ||=
          T.let(
            "#{source_branch_name}-temp-#{SecureRandom.uuid[0..6]}",
            T.nilable(String)
          )
      end

      sig do
        params(branch_name: String, old_commit: String, new_commit: String)
          .returns(Dependabot::Clients::Azure::JsonObject)
      end
      def update_branch(branch_name, old_commit, new_commit)
        azure_client_for_source.update_ref(
          branch_name,
          old_commit,
          new_commit
        )
      end

      sig { params(response: Dependabot::Clients::Azure::JsonObject).returns(RefUpdateOutcome) }
      def ref_update_outcome(response)
        success = object_boolean(response, "success", "updated ref")
        message = object_optional_string(response, "customMessage", "updated ref") unless success
        RefUpdateOutcome.new(success: success, message: message)
      end

      # For updating source branch, we require the latest commit for the source branch.
      sig { returns(SourceCommit) }
      def commit_being_updated
        @commit_being_updated = T.let(@commit_being_updated, T.nilable(SourceCommit))
        return @commit_being_updated if @commit_being_updated

        commit = azure_client_for_source.commits(source_branch_name).first
        raise PullRequestUpdateFailed, "source branch commits must contain at least one object" unless commit

        @commit_being_updated = SourceCommit.new(
          id: object_string(commit, "commitId", "commit"),
          message: object_string(commit, "comment", "commit")
        )
      end

      sig { returns(String) }
      def old_source_branch_commit
        commit_being_updated.id
      end

      sig { returns(String) }
      def commit_message
        commit_being_updated.message
      end

      sig { params(object: T::Hash[String, Object], key: String, context: String).returns(String) }
      def object_string(object, key, context)
        value = object[key]
        return value if value.is_a?(String)

        raise PullRequestUpdateFailed, "#{context} #{key} must be a string"
      end

      sig { params(object: T::Hash[String, Object], key: String, context: String).returns(T.nilable(String)) }
      def object_optional_string(object, key, context)
        value = object[key]
        return if value.nil?
        return value if value.is_a?(String)

        raise PullRequestUpdateFailed, "#{context} #{key} must be a string or nil"
      end

      sig { params(object: T::Hash[String, Object], key: String, context: String).returns(T::Boolean) }
      def object_boolean(object, key, context)
        value = object[key]
        return value if value == true || value == false
        return false if value.nil?

        raise PullRequestUpdateFailed, "#{context} #{key} must be a boolean or nil"
      end

      sig do
        params(object: T::Hash[String, Object], key: String, context: String)
          .returns(T::Array[T::Hash[String, Object]])
      end
      def object_array(object, key, context)
        value = object[key]
        raise PullRequestUpdateFailed, "#{context} #{key} must be an array" unless value.is_a?(Array)

        value.map do |entry|
          parsed_entry = T.cast(entry, Object)
          raise PullRequestUpdateFailed, "#{context} entry must be an object" unless parsed_entry.is_a?(Hash)

          T.let(parsed_entry, T::Hash[String, Object])
        end
      end
    end
  end
end
