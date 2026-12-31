# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

module Dependabot
  module Package
    class NpmGitRequirement < T::ImmutableStruct
      extend T::Sig

      GIT_URL_REGEX = %r{
        (?<git_prefix>^|^git.*?|^github:|^bitbucket:|^gitlab:|github\.com/)
        (?<username>[a-z0-9-]+)/
        (?<repo>[a-z0-9_.-]+)
        (
          (?:\#semver:(?<semver>.+))|
          (?:\#(?=[\^~=<>*])(?<semver>.+))|
          (?:\#(?<ref>.+))
        )?$
      }ix

      const :url, String
      const :ref, T.nilable(String)
      const :semver, T.nilable(String)

      sig { params(requirement: String).returns(T.nilable(NpmGitRequirement)) }
      def self.parse(requirement)
        match = requirement.match(GIT_URL_REGEX)
        return unless match

        host = host_for(T.must(match[:git_prefix]))
        new(
          url: "https://#{host}/#{T.must(match[:username])}/#{T.must(match[:repo])}",
          ref: match[:ref],
          semver: match[:semver]
        )
      end

      sig { params(prefix: String).returns(String) }
      def self.host_for(prefix)
        if prefix.include?("git@") || prefix.include?("://")
          T.must(prefix.split("git@").last)
           .sub(%r{.*?://}, "")
           .sub(%r{[:/]$}, "")
           .split("#").first.to_s
        elsif prefix.include?("bitbucket") then "bitbucket.org"
        elsif prefix.include?("gitlab") then "gitlab.com"
        else
          "github.com"
        end
      end
      private_class_method :host_for

      sig { returns({ type: String, url: String, branch: NilClass, ref: T.nilable(String) }) }
      def source
        { type: "git", url: url, branch: nil, ref: ref }
      end
    end
  end
end
