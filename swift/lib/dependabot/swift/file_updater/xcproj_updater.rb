# typed: strong
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/errors"
require "dependabot/shared_helpers"
require "dependabot/file_updaters/base"
require "dependabot/swift/url_helpers"

module Dependabot
  module Swift
    class FileUpdater < Dependabot::FileUpdaters::Base
      # Updates version requirements of remote Swift packages in project.xcproj,
      # the JSON project format that Xcode 27.2 and later use by default.
      #
      # The file is edited in place instead of being re-serialized: Xcode writes
      # it in a canonical layout (trailing commas, one-line objects) that a JSON
      # generator would not reproduce, so re-serializing would rewrite the whole
      # file. Only the version strings change.
      class XcprojUpdater
        extend T::Sig

        # [from, to, text]: the characters from...to are replaced with text.
        Edit = T.type_alias { [Integer, Integer, String] }

        # A string or a comment. Looking for both in one pass is what tells the
        # "//" of a repository URL from a comment, and a quote in a comment from
        # the start of a string.
        STRING_OR_COMMENT = %r{"(?:[^"\\]|\\.)*"|//[^\n]*|/\*.*?\*/}m
        # Stands in for the text of a comment while the file is searched. To the
        # patterns below it is whitespace, and the file itself cannot contain it
        # (JSON allows it neither between values nor in a string), so it also
        # shows where a comment was.
        COMMENT_FILLER = "\v"

        # An object nested at most one level deep. A package is one of these: its
        # only nested object is the version constraint, which holds strings only.
        # Properties are looked up inside the object, so their order does not
        # matter (Xcode writes "kind", "repository", "version", but other tools
        # and hand edits may not).
        PACKAGE_OBJECT = /\{(?:[^{}]|\{[^{}]*\})*\}/m
        REPOSITORY_VALUE = /"repository"\s*:\s*(?<url>"(?:[^"\\]|\\.)*")/
        VERSION_OBJECT = /"version"\s*:\s*\{(?<constraint>[^}]*)\}/m

        SINGLE_VERSION_KEYS = %w(version up-to-next-major-version up-to-next-minor-version version-range-min).freeze
        VERSION_RANGE_PATTERN = /"version-range"\s*:\s*"(?<value>[^"]*?)\.\.</
        VERSION_RANGE_PAIR_PATTERN = /
            "version-range-min"\s*:\s*"(?<min>[^"]*)"\s*,\s*
            "version-range-max"\s*:\s*"(?<max>[^"]*)"
          /mx
        BASIC_VERSION_PATTERN = /\A[0-9.]+\z/

        sig do
          params(
            xcproj_file: Dependabot::DependencyFile,
            dependencies: T::Array[Dependabot::Dependency]
          ).void
        end
        def initialize(xcproj_file:, dependencies:)
          @xcproj_file = xcproj_file
          @dependencies = dependencies
        end

        sig { returns(String) }
        def updated_xcproj_content
          content = xcproj_file.content
          unless content
            raise Dependabot::DependencyFileNotParseable.new(
              xcproj_file.name,
              "#{xcproj_file.name} has no content"
            )
          end

          dep_lookup = dependencies.to_h { |dep| [dep.name, dep] }
          updated = +""
          copied = 0

          without_comments(content).scan(PACKAGE_OBJECT) do
            package = T.must(Regexp.last_match)
            edit = package_edit(T.must(package[0]), dep_lookup)
            next unless edit

            start = package.begin(0)
            updated << T.must(content[copied...(start + edit[0])]) << edit[2]
            copied = start + edit[1]
          end

          updated << T.must(content[copied..])
        end

        private

        sig { returns(Dependabot::DependencyFile) }
        attr_reader :xcproj_file

        sig { returns(T::Array[Dependabot::Dependency]) }
        attr_reader :dependencies

        # Xcode reads the file as JSON5, so it may hold comments. Packages are
        # looked for in a copy without them, where nothing in a comment can pass
        # for a key or a brace. Offsets are the same in both, so what is found in
        # the copy is replaced in the original.
        sig { params(content: String).returns(String) }
        def without_comments(content)
          content.gsub(STRING_OR_COMMENT) do |token|
            token.start_with?('"') ? token : COMMENT_FILLER * token.length
          end
        end

        sig do
          params(package: String, dep_lookup: T::Hash[String, Dependabot::Dependency]).returns(T.nilable(Edit))
        end
        def package_edit(package, dep_lookup)
          url = decode_string(package[REPOSITORY_VALUE, :url])
          version = url && dep_lookup[normalize_url(url)]&.version
          constraint = VERSION_OBJECT.match(package)
          return unless version && constraint

          edit = constraint_edit(T.must(constraint[:constraint]), version)
          return unless edit

          offset = constraint.begin(:constraint)
          [offset + edit[0], offset + edit[1], edit[2]]
        end

        # The URL as XcprojParser reads it. A JSON string may escape characters
        # ("https:\/\/..."), which would otherwise not match the dependency.
        sig { params(literal: T.nilable(String)).returns(T.nilable(String)) }
        def decode_string(literal)
          value = T.cast(literal && JSON.parse(literal), Object)
          value if value.is_a?(String)
        rescue JSON::ParserError
          nil
        end

        sig { params(url: String).returns(String) }
        def normalize_url(url)
          UrlHelpers.normalize_name(SharedHelpers.scp_to_standard(url))
        end

        # Same rules as PbxprojUpdater: exact versions are replaced, the lower
        # bound of every other version requirement is raised, and branch or
        # revision requirements are left alone.
        sig { params(constraint: String, target_version: String).returns(T.nilable(Edit)) }
        def constraint_edit(constraint, target_version)
          return if constraint.match?(/"(?:branch|revision)"\s*:/)

          key = SINGLE_VERSION_KEYS.find { |k| constraint.match?(/"#{Regexp.escape(k)}"\s*:/) }
          return version_range_pair_edit(constraint, target_version) if key == "version-range-min"

          value = if key
                    constraint.match(/"#{Regexp.escape(key)}"\s*:\s*"(?<value>[^"]*)"/)
                  else
                    VERSION_RANGE_PATTERN.match(constraint)
                  end
          [value.begin(:value), value.end(:value), target_version] if value
        end

        # Xcode only uses the version-range-min / version-range-max pair when a
        # bound is not a plain dotted number, and writes "version-range":
        # "MIN..<MAX" otherwise. Keep that canonical form after the update,
        # unless a comment between the two keys would be lost with them.
        sig { params(constraint: String, target_version: String).returns(T.nilable(Edit)) }
        def version_range_pair_edit(constraint, target_version)
          pair = VERSION_RANGE_PAIR_PATTERN.match(constraint)
          return unless pair

          max_version = T.must(pair[:max])
          if basic_version?(target_version) && basic_version?(max_version) && !pair.to_s.include?(COMMENT_FILLER)
            [pair.begin(0), pair.end(0), "\"version-range\": \"#{target_version}..<#{max_version}\""]
          else
            [pair.begin(:min), pair.end(:min), target_version]
          end
        end

        sig { params(version: String).returns(T::Boolean) }
        def basic_version?(version)
          version.match?(BASIC_VERSION_PATTERN)
        end
      end
    end
  end
end
