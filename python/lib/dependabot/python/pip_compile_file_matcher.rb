# typed: strong
# frozen_string_literal: true

require "pathname"
require "shellwords"

require "dependabot/python/name_normaliser"
require "dependabot/python/requirement_parser"

module Dependabot
  module Python
    class PipCompileFileMatcher
      extend T::Sig

      OPTIONS_WITH_VALUES = %w(
        -c --constraint -f --find-links -i --index-url --extra-index-url -o --output-file
        -P --upgrade-package --allow-unsafe-package --unsafe-package --annotation-style
        --cache-dir --cert --client-cert --config --extra --max-rounds --newline
        --no-binary --only-binary --pip-args --resolver --trusted-host
      ).freeze

      sig { params(requirements_in_files: T::Array[DependencyFile]).void }
      def initialize(requirements_in_files)
        @requirements_in_files = requirements_in_files
      end

      sig { params(file: Dependabot::DependencyFile).returns(T::Boolean) }
      def lockfile_for_pip_compile_file?(file)
        return false unless requirements_in_files.any? && file.name.end_with?(".txt")

        !!(manifest_for_lockfile_name(file.name) || compile_header(file))
      end

      sig { params(file: Dependabot::DependencyFile).returns(T.nilable(Dependabot::DependencyFile)) }
      def manifest_for_pip_compile_lockfile(file)
        manifests = manifests_for_pip_compile_lockfile(file)
        named_manifest = manifest_for_lockfile_name(file.name)
        return named_manifest if named_manifest && manifests.include?(named_manifest)

        manifests.first
      end

      sig { params(file: Dependabot::DependencyFile).returns(T::Array[Dependabot::DependencyFile]) }
      def manifests_for_pip_compile_lockfile(file)
        return [] unless lockfile_for_pip_compile_file?(file)

        manifests = known_manifests_for_lockfile(file)
        manifests.empty? ? requirements_in_files : manifests
      end

      sig { params(filename: String, files: T::Array[DependencyFile]).returns(T::Array[DependencyFile]) }
      def compiled_files_for_manifest(filename, files)
        matches = files.select { |file| known_manifests_for_lockfile(file).any? { |input| input.name == filename } }
        # Prefer explicitly configured outputs when choosing a single output to resolve.
        matches.partition { |file| compile_header(file) }.flatten
      end

      sig { params(dependency: Dependency, files: T::Array[DependencyFile]).returns(T::Boolean) }
      def unsupported_output_for?(dependency, files)
        paths = dependency.requirements.filter_map(&:file)
        name = NameNormaliser.normalise(dependency.name)
        files.any? do |file|
          header = compile_header(file)
          next false unless header && unsupported_header?(header)

          constraints = header_manifests(header, file.name, constraint_paths(header))
          inputs = manifests_for_pip_compile_lockfile(file) + constraints
          inputs.any? { |manifest| paths.include?(manifest.name) } || output_contains_pin?(file, name)
        end
      end

      private

      sig { params(file: Dependabot::DependencyFile).returns(T::Array[Dependabot::DependencyFile]) }
      def known_manifests_for_lockfile(file)
        return [] unless requirements_in_files.any? && file.name.end_with?(".txt")

        header = compile_header(file)
        return [manifest_for_lockfile_name(file.name)].compact unless header

        header_manifests(header, file.name, source_paths(header))
      end

      sig { returns(T::Array[DependencyFile]) }
      attr_reader :requirements_in_files

      sig { params(file: Dependabot::DependencyFile).returns(T.nilable(String)) }
      def compile_header(file)
        filename = Regexp.union(file.name, File.basename(file.name))
        output_option = %r{--output-file[= \t]+["']?(?:\./)?#{filename}["']?(?=[ \t\r\n]|\z)}
        file.content&.match(/^[ \t]*\#[^\r\n]*#{output_option}[^\r\n]*/)&.to_s
      end

      sig { params(header: String, filename: String, paths: T::Array[String]).returns(T::Array[DependencyFile]) }
      def header_manifests(header, filename, paths)
        tokens = Shellwords.split(header)
        output = output_path_from_header(tokens)
        relative_output = !output.nil? && Pathname.new(output).cleanpath.to_s != filename
        paths.filter_map do |path|
          manifest_for_header_path(path, File.dirname(filename), relative_output)
        end
      rescue ArgumentError
        []
      end

      sig { params(header: String).returns(T::Array[String]) }
      def source_paths(header)
        tokens = command_arguments(header)
        sources = T.let([], T::Array[String])
        while (token = tokens.shift)
          return sources + tokens if token == "--"
          next tokens.shift if OPTIONS_WITH_VALUES.include?(token)
          next if token.start_with?("-")

          sources << token
        end
        sources
      end

      sig { params(header: String).returns(T::Array[String]) }
      def constraint_paths(header)
        tokens = command_arguments(header)
        tokens.each_with_index.filter_map do |token, index|
          case token
          when "-c", "--constraint" then tokens[index + 1]
          when /\A--constraint=/ then token.delete_prefix("--constraint=")
          when /\A-c.+/ then token.delete_prefix("-c").delete_prefix("=")
          end
        end
      end

      sig { params(header: String).returns(T::Array[String]) }
      def command_arguments(header)
        tokens = Shellwords.split(header)
        tokens.drop_while { |token| File.basename(token) != "pip-compile" }.drop(1)
      rescue ArgumentError
        []
      end

      sig { params(header: String).returns(T::Boolean) }
      def unsupported_header?(header)
        sources = source_paths(header)
        # The compiler can only replay one input and cannot replay a command-line constraint.
        sources.length != 1 || !T.must(sources.first).end_with?(".in") || constraint_paths(header).any?
      end

      sig { params(file: DependencyFile, name: String).returns(T::Boolean) }
      def output_contains_pin?(file, name)
        file.content.to_s.each_line.any? do |line|
          match = line.match(RequirementParser::INSTALL_REQ_WITH_REQUIREMENT)
          match && NameNormaliser.normalise(T.must(match[:name])) == name
        end
      end

      sig { params(tokens: T::Array[String]).returns(T.nilable(String)) }
      def output_path_from_header(tokens)
        index = tokens.index("--output-file")
        return tokens[index + 1] if index

        tokens.find { |token| token.start_with?("--output-file=") }&.delete_prefix("--output-file=")
      end

      sig { params(path: String, directory: String, relative_output: T::Boolean).returns(T.nilable(DependencyFile)) }
      def manifest_for_header_path(path, directory, relative_output)
        root_path = Pathname.new(path)
        paths = [root_path, Pathname.new(directory).join(root_path)]
        paths.reverse! if relative_output
        paths.filter_map do |input|
          requirements_in_files.find { |file| file.name == input.cleanpath.to_s }
        end.first
      end

      sig { params(lockfile_name: String).returns(T.nilable(Dependabot::DependencyFile)) }
      def manifest_for_lockfile_name(lockfile_name)
        basename = lockfile_name.gsub(/\.txt$/, "")
        requirements_in_files.find { |f| f.name == basename + ".in" }
      end
    end
  end
end
