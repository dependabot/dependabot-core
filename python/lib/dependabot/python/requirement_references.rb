# typed: strong
# frozen_string_literal: true

require "pathname"
require "shellwords"
require "sorbet-runtime"

require "dependabot/dependency_file"

module Dependabot
  module Python
    module RequirementReferences
      extend T::Sig

      CHILD_REQUIREMENT_REGEX = /^-r\s?(?<path>.*\.(?:txt|in))/
      CONSTRAINT_REGEX = /^-c\s?(?<path>.*\.(?:txt|in))/
      DIRECTIVE_REGEX = /\A\s*(?:-[rc]\s*|--(?:requirement|constraint)(?:\s+|=))(?<argument>.+)/

      # Keep local includes intact without letting pip resolve another directory's files into this snapshot.
      sig { params(file: Dependabot::DependencyFile).void }
      def self.remove_cross_directory_references!(file)
        content = file.content
        return if content.nil?

        logical_line = +""
        filtered = +""
        content.each_line do |line|
          logical_line << line
          next if line.end_with?("\\\n", "\\\r\n")

          filtered << logical_line unless cross_directory_reference?(logical_line.gsub(/\\\r?\n/, ""))
          logical_line.clear
        end
        file.content = filtered << logical_line
      end

      sig { params(line: String).returns(T::Boolean) }
      def self.cross_directory_reference?(line)
        argument = line.sub(/(^|\s+)#.*$/, "").match(DIRECTIVE_REGEX)&.[](:argument)
        return false unless argument

        path = Shellwords.split(argument).first
        return false unless path

        File.dirname(Pathname.new(path).cleanpath.to_path) != "."
      rescue ArgumentError
        # Leave malformed directives for the requirements parser to report.
        false
      end
      private_class_method :cross_directory_reference?

      # Resolves the sibling paths a requirements file references via `-r`/`-c`, returning repo-relative
      # cleanpaths (matching fetched DependencyFile names).
      sig { params(file: Dependabot::DependencyFile).returns(T::Array[String]) }
      def self.paths(file)
        content = file.content
        return [] if content.nil?

        current_dir = File.dirname(file.name)
        referenced = content.scan(CHILD_REQUIREMENT_REGEX).flatten + content.scan(CONSTRAINT_REGEX).flatten

        referenced.map do |path|
          resolved = current_dir == "." ? path : File.join(current_dir, path)
          Pathname.new(resolved).cleanpath.to_path
        end
      end
    end
  end
end
