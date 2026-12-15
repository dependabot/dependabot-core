# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/dependency_file"
require "dependabot/errors"
require "dependabot/python/name_normaliser"
require "dependabot/python/requirement"

module Dependabot
  module Python
    class RequirementParser
      extend T::Sig

      NAME = /[a-zA-Z0-9](?:[a-zA-Z0-9\-_\.]*[a-zA-Z0-9])?/
      EXTRA = /[a-zA-Z0-9\-_\.]+/
      COMPARISON = /===|==|>=|<=|<|>|~=|!=/
      VERSION = /([1-9][0-9]*!)?[0-9]+[a-zA-Z0-9\-_.*]*(\+[0-9a-zA-Z]+(\.[0-9a-zA-Z]+)*)?/

      REQUIREMENT = /(?<comparison>#{COMPARISON})\s*\\?\s*v?(?<version>#{VERSION})/
      HASH = /--hash=(?<algorithm>.*?):(?<hash>.*?)(?=\s|\\|$)/
      REQUIREMENTS = /#{REQUIREMENT}(\s*,\s*\\?\s*#{REQUIREMENT})*/
      HASHES = /#{HASH}(\s*\\?\s*#{HASH})*/
      MARKER_OP = /\s*(#{COMPARISON}|(\s*in)|(\s*not\s*in))/
      PYTHON_STR_C = %r{[a-zA-Z0-9\s\(\)\.\{\}\-_\*#:;/\?\[\]!~`@\$%\^&=\+\|<>]}
      PYTHON_STR = /('(#{PYTHON_STR_C}|")*'|"(#{PYTHON_STR_C}|')*")/
      ENV_VAR =
        /python_version|python_full_version|os_name|sys_platform|
         platform_release|platform_system|platform_version|platform_machine|
         platform_python_implementation|implementation_name|
         implementation_version/x
      MARKER_VAR = /\s*(#{ENV_VAR}|#{PYTHON_STR})/
      MARKER_EXPR_ONE = /#{MARKER_VAR}#{MARKER_OP}#{MARKER_VAR}/
      MARKER_EXPR = /(#{MARKER_EXPR_ONE}|\(\s*|\s*\)|\s+and\s+|\s+or\s+)+/

      INSTALL_REQ_WITH_REQUIREMENT =
        /\s*\\?\s*(?<name>#{NAME})
          \s*\\?\s*(\[\s*(?<extras>#{EXTRA}(\s*,\s*#{EXTRA})*)\s*\])?
          \s*\\?\s*\(?(?<requirements>#{REQUIREMENTS})\)?
          \s*\\?\s*(;\s*(?<markers>#{MARKER_EXPR}))?
          \s*\\?\s*(?<hashes>#{HASHES})?
          \s*#*\s*(?<comment>.+)?
        /x

      INSTALL_REQ_WITHOUT_REQUIREMENT =
        /^\s*\\?\s*(?<name>#{NAME})
          \s*\\?\s*(\[\s*(?<extras>#{EXTRA}(\s*,\s*#{EXTRA})*)\s*\])?
          \s*\\?\s*(;\s*(?<markers>#{MARKER_EXPR}))?
          \s*\\?\s*(?<hashes>#{HASHES})?
          \s*#*\s*(?<comment>.+)?$
        /x

      VALID_REQ_TXT_REQUIREMENT =
        /^\s*\\?\s*(?<name>#{NAME})
          \s*\\?\s*(\[\s*(?<extras>#{EXTRA}(\s*,\s*#{EXTRA})*)\s*\])?
          \s*\\?\s*\(?(?<requirements>#{REQUIREMENTS})?\)?
          \s*\\?\s*(;\s*(?<markers>#{MARKER_EXPR}))?
          \s*\\?\s*(?<hashes>#{HASHES})?
          \s*(\#+\s*(?<comment>.*))?$
        /x

      NAME_WITH_EXTRAS =
        /\s*\\?\s*(?<name>#{NAME})
          (\s*\\?\s*\[\s*(?<extras>#{EXTRA}(\s*,\s*#{EXTRA})*)\s*\])?
        /x

      sig { params(file: Dependabot::DependencyFile).returns(String) }
      def self.content_for_helper(file)
        content = file.content
        return content.to_s if file.path.end_with?(".tar.gz", ".whl", ".zip")
        raise Dependabot::DependencyFileNotParseable, file.path if content.nil?

        content.lines
               .reject { |line| line.match?(/^['"]?(?<path>\..*?)(?=\[|#|'|"|$)/) }
               .reject { |line| line.match?(/^(?:-e)\s+['"]?(?<path>.*?)(?=\[|#|'|"|$)/) }
               .join
      end

      class CompiledRequirement < T::ImmutableStruct
        extend T::Sig

        const :text, String
        const :name, String
        const :version, String
        const :hashes, T.nilable(String)
        const :algorithm, T.nilable(String)

        sig { returns(String) }
        def required_algorithm
          algorithm || raise(TypeError, "Missing hash algorithm for #{name}")
        end
      end

      sig { params(content: String).returns(T::Array[CompiledRequirement]) }
      def self.compiled_requirements(content)
        entries = T.let([], T::Array[CompiledRequirement])
        content.scan(/^#{INSTALL_REQ_WITH_REQUIREMENT}/o) do
          match = T.must(Regexp.last_match)
          entries << CompiledRequirement.new(
            text: match.to_s,
            name: T.must(match[:name]),
            version: T.must(match[:version]),
            hashes: match[:hashes],
            algorithm: match[:algorithm]
          )
        end
        entries
      end

      # Parses a single pip requirement string (e.g. "types-requests==2.31.0.10")
      # into a structured hash. Returns nil if the string is not a valid requirement
      # or has no version constraint.
      sig { params(dependency_string: String).returns(T.nilable(T::Hash[Symbol, T.nilable(String)])) }
      def self.parse(dependency_string)
        match = dependency_string.strip.match(VALID_REQ_TXT_REQUIREMENT)
        return nil unless match

        name = T.must(match[:name])
        requirements_string = match[:requirements]
        return nil if requirements_string.nil? || requirements_string.strip.empty?

        version = extract_pinned_version(requirements_string)
        return nil unless version

        {
          name: name,
          normalised_name: NameNormaliser.normalise(name),
          version: version,
          requirement: requirements_string,
          extras: match[:extras],
          markers: match[:markers]
        }
      end

      # Extracts the pinned or lower-bound version from a requirement string.
      # For "==2.31.0" returns "2.31.0", for ">=1.0,<2.0" returns "1.0".
      sig { params(requirements_string: String).returns(T.nilable(String)) }
      def self.extract_pinned_version(requirements_string)
        requirement = Dependabot::Python::Requirement.new(requirements_string)
        constraints = T.let(requirement.requirements, T::Array[[String, Gem::Version]])

        exact_pin = constraints.find do |pair|
          op = pair[0]
          op == "==" || op == "="
        end
        return exact_pin[1].to_s if exact_pin

        lower_bound_operators = %w(>= > ~>).freeze
        lower_bound = constraints.find { |pair| lower_bound_operators.include?(pair[0]) }
        return lower_bound[1].to_s if lower_bound

        nil
      rescue Gem::Requirement::BadRequirementError
        fallback = requirements_string.match(/(?:==|>=|~=)\s*(?<version>[^\s,<>!=]+)/)
        fallback ? fallback[:version] : nil
      end

      private_class_method :extract_pinned_version
    end
  end
end
