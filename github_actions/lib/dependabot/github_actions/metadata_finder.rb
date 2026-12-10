# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/github_actions/constants"
require "dependabot/metadata_finders"
require "dependabot/metadata_finders/base"

module Dependabot
  module GithubActions
    class MetadataFinder < Dependabot::MetadataFinders::Base
      extend T::Sig

      private

      # The source is the action named in the workflow file
      sig { override.returns(T::Boolean) }
      def source_from_package_metadata?
        false
      end

      sig { override.returns(T.nilable(Dependabot::Source)) }
      def look_up_source
        requirement = dependency.requirements.find(&:source_hash)
        url = requirement&.source_string("url") ||
              "https://#{source_hostname}/#{dependency.name}"
        Source.from_url(url)
      end

      sig { returns(String) }
      def source_hostname
        ghe_cred = credentials.find { |c| c["type"] == "git_source" && c["host"] != GITHUB_COM }
        ghe_cred&.fetch("host", nil) || GITHUB_COM
      end
    end
  end
end

Dependabot::MetadataFinders
  .register("github_actions", Dependabot::GithubActions::MetadataFinder)
