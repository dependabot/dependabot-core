# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/dependency"
require "dependabot/error_report_context"
require "dependabot/python/requirement_parser"
require "dependabot/python/file_updater"
require "dependabot/shared_helpers"
require "dependabot/python/native_helpers"
require "dependabot/python/name_normaliser"
require "dependabot/python/dependency_hashes"

module Dependabot
  module Python
    class FileUpdater
      class RequirementReplacer
        extend T::Sig

        PACKAGE_NOT_FOUND_ERROR = "PackageNotFoundError"

        CERTIFICATE_VERIFY_FAILED = /CERTIFICATE_VERIFY_FAILED/

        sig do
          params(
            content: String,
            dependency_name: String,
            old_requirement: T.nilable(String),
            new_requirement: T.nilable(String),
            new_hash_version: T.nilable(String),
            index_urls: T.nilable(T::Array[T.nilable(String)]),
            dependency_file_name: T.nilable(String)
          ).void
        end
        def initialize(
          content:,
          dependency_name:,
          old_requirement:,
          new_requirement:,
          new_hash_version: nil,
          index_urls: nil,
          dependency_file_name: nil
        )
          @content = content
          @dependency_name = T.let(normalise(dependency_name), String)
          @old_requirement = old_requirement
          @new_requirement = new_requirement
          @new_hash_version = new_hash_version
          @index_urls = index_urls
          @dependency_file_name = dependency_file_name
        end

        sig { returns(String) }
        def updated_content
          updated_content =
            content.gsub(original_declaration_replacement_regex) do |mtch|
              # If the "declaration" is setting an option (e.g., no-binary)
              # ignore it, since it isn't actually a declaration
              next mtch if Regexp.last_match&.pre_match&.match?(/--.*\z/)

              updated_matched_declaration(mtch)
            end

          if old_requirement != new_requirement && content == updated_content
            raise replacement_error("Expected content to change!")
          end

          updated_content
        end

        private

        sig { returns(String) }
        attr_reader :content

        sig { returns(String) }
        attr_reader :dependency_name

        sig { returns(T.nilable(String)) }
        attr_reader :old_requirement

        sig { returns(T.nilable(String)) }
        attr_reader :new_requirement

        sig { returns(T.nilable(String)) }
        attr_reader :new_hash_version

        sig { returns(T.nilable(String)) }
        attr_reader :dependency_file_name

        # Attaches the file and requirements being replaced, which the replacer's
        # own error messages don't include, to help debug them from Sentry.
        sig { params(message: String).returns(RuntimeError) }
        def replacement_error(message)
          error = RuntimeError.new(message)
          Dependabot::ErrorReportContext.attach(
            error,
            {
              dependency_file: dependency_file_name,
              dependency_name: dependency_name,
              old_requirement: old_requirement,
              new_requirement: new_requirement
            }
          )
          error
        end

        sig { returns(T::Boolean) }
        def update_hashes?
          !new_hash_version.nil?
        end

        sig { returns(T.nilable(String)) }
        def updated_requirement_string
          new_req_string = new_requirement

          new_req_string = new_req_string&.gsub(/,\s*/, ", ") if add_space_after_commas?

          if add_space_after_operators?
            new_req_string =
              new_req_string
              &.gsub(/(#{RequirementParser::COMPARISON})\s*(?=\d)/o, '\1 ')
          end

          new_req_string
        end

        # Builds updated declaration from the actual matched text, preserving
        # whatever extras (or lack thereof) appeared in the original match.
        sig { params(matched_declaration: String).returns(String) }
        def updated_matched_declaration(matched_declaration)
          updated = if old_requirement
                      matched_declaration
                        .sub(RequirementParser::REQUIREMENTS, updated_requirement_string || "")
                    else
                      matched_declaration
                        .sub(RequirementParser::NAME_WITH_EXTRAS) { |nm| nm + (updated_requirement_string || "") }
                    end

          return updated unless update_hashes? && matched_declaration.match?(RequirementParser::HASHES)

          algorithm = T.must(matched_declaration.match(RequirementParser::HASHES))
                       .named_captures.fetch("algorithm")
          separator = hash_separator(old_requirement)
          updated.sub(
            RequirementParser::HASHES,
            package_hashes_for(
              name: dependency_name,
              version: new_hash_version,
              algorithm: algorithm
            ).join(separator)
          )
        end

        sig { returns(T::Boolean) }
        def add_space_after_commas?
          original_dependency_declaration_string(old_requirement)
            .match(RequirementParser::REQUIREMENTS)
            .to_s.include?(", ")
        end

        sig { returns(T::Boolean) }
        def add_space_after_operators?
          original_dependency_declaration_string(old_requirement)
            .match(RequirementParser::REQUIREMENTS)
            .to_s.match?(/#{RequirementParser::COMPARISON}\s+\d/o)
        end

        sig { returns(Regexp) }
        def original_declaration_replacement_regex
          original_string =
            original_dependency_declaration_string(old_requirement)
          match_data = T.must(original_string.match(RequirementParser::NAME_WITH_EXTRAS))
          name_escaped = Regexp.escape(T.must(match_data[:name]))
          # Everything after name+extras (the requirement/markers/hashes portion)
          after_name_extras = T.must(original_string[T.must(match_data[0]).length..]).strip
          after_escaped = Regexp.escape(after_name_extras)
          # Match the dependency name with any extras (or none), followed by the requirement.
          # This ensures a single gsub handles all extras variants of the same dependency.
          # The requirement must end where the declaration's own specifiers end: ">=2.7.0" is the start of
          # ">=2.7.0,<3.0.0" and ">=2.7.0,!=2.9.0; sys_platform == 'win32'", which are other declarations.
          /(?<![\-\w\.\[])#{name_escaped}\s*\\?\s*(?:\[[^\]]*\])?\s*\\?\s*
           #{after_escaped}(?![\-\w\.]|\s*,\s*\\?\s*[<>=!~])/x
        end

        sig { params(requirement: T.nilable(String)).returns(T::Boolean) }
        def requirement_includes_hashes?(requirement)
          original_dependency_declaration_string(requirement)
            .match?(RequirementParser::HASHES)
        end

        sig { params(requirement: T.nilable(String)).returns(T.nilable(String)) }
        def hash_algorithm(requirement)
          return unless requirement_includes_hashes?(requirement)

          matches = T.must(original_dependency_declaration_string(requirement).match(RequirementParser::HASHES))
          matches.named_captures.fetch("algorithm")
        end

        sig { params(requirement: T.nilable(String)).returns(String) }
        def hash_separator(requirement)
          return "" unless requirement_includes_hashes?(requirement)

          hash_regex = RequirementParser::HASH
          matches = T.must(
            original_dependency_declaration_string(requirement)
                        .match(/#{hash_regex}((?<separator>\s*\\?\s*?)#{hash_regex})*/)
          )
          current_separator = matches.named_captures.fetch("separator")

          hash_matches = T.must(
            T.must(
              original_dependency_declaration_string(requirement)
                          .match(RequirementParser::HASH)
            ).pre_match.match(/(?<separator>\s*\\?\s*?)\z/)
          )
          default_separator = hash_matches
                              .named_captures.fetch("separator")

          current_separator || default_separator || ""
        end

        sig { params(name: String, version: T.nilable(String), algorithm: T.nilable(String)).returns(T::Array[String]) }
        def package_hashes_for(name:, version:, algorithm:)
          index_urls = @index_urls || [nil]

          index_urls.map do |index_url|
            args = [name, version, algorithm]
            args << index_url unless index_url.nil?

            begin
              result = SharedHelpers.run_helper_subprocess(
                command: "pyenv exec python3 #{NativeHelpers.python_helper_path}",
                function: "get_dependency_hash",
                args: args
              )
            rescue SharedHelpers::HelperSubprocessFailed => e
              requirement_error_handler(e)

              raise unless e.message.include?("PackageNotFoundError")

              next
            end

            next if result.nil?

            return DependencyHashes.from_helper_result(result).map do |hash|
              "--hash=#{algorithm}:#{hash}"
            end
          end

          raise Dependabot::DependencyFileNotResolvable, "Unable to find hashes for package #{name}"
        end

        sig { params(old_req: T.nilable(String)).returns(String) }
        def original_dependency_declaration_string(old_req)
          matches = []

          dec =
            if old_req.nil?
              regex = RequirementParser::INSTALL_REQ_WITHOUT_REQUIREMENT
              content.scan(regex) { matches << Regexp.last_match }
              matches.find { |m| normalise(m[:name]) == dependency_name }
            else
              regex = RequirementParser::INSTALL_REQ_WITH_REQUIREMENT
              content.scan(regex) { matches << Regexp.last_match }
              matches
                .select { |m| normalise(m[:name]) == dependency_name }
                .find { |m| requirements_match(m[:requirements], old_req) }
            end

          raise replacement_error("Declaration not found for #{dependency_name}!") unless dec

          dec.to_s.strip
        end

        sig { params(name: String).returns(String) }
        def normalise(name)
          NameNormaliser.normalise(name)
        end

        sig { params(req1: T.nilable(String), req2: T.nilable(String)).returns(T::Boolean) }
        def requirements_match(req1, req2)
          req1&.split(",")&.map { |r| r.gsub(/\s/, "") }&.sort ==
            req2&.split(",")&.map { |r| r.gsub(/\s/, "") }&.sort
        end

        public

        sig { params(error: Exception).void }
        def requirement_error_handler(error)
          Dependabot.logger.warn(error.message)

          return unless error.message.match?(CERTIFICATE_VERIFY_FAILED)

          msg = "Error resolving dependency."
          raise DependencyFileNotResolvable, msg
        end
      end
    end
  end
end
