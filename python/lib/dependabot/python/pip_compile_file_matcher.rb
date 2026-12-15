# typed: strong
# frozen_string_literal: true

require "pathname"
require "shellwords"

module Dependabot
  module Python
    class PipCompileFileMatcher
      extend T::Sig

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

      private

      sig { params(file: Dependabot::DependencyFile).returns(T::Array[Dependabot::DependencyFile]) }
      def known_manifests_for_lockfile(file)
        return [] unless requirements_in_files.any? && file.name.end_with?(".txt")

        header = compile_header(file)
        return [manifest_for_lockfile_name(file.name)].compact unless header

        manifests_from_header(header, file.name)
      end

      sig { returns(T::Array[DependencyFile]) }
      attr_reader :requirements_in_files

      sig { params(file: Dependabot::DependencyFile).returns(T.nilable(String)) }
      def compile_header(file)
        filename = Regexp.union(file.name, File.basename(file.name))
        output_option = %r{--output-file[= \t]+["']?(?:\./)?#{filename}["']?(?=[ \t\r\n]|\z)}
        file.content&.match(/^[ \t]*\#[^\r\n]*#{output_option}[^\r\n]*/)&.to_s
      end

      sig { params(header: String, filename: String).returns(T::Array[Dependabot::DependencyFile]) }
      def manifests_from_header(header, filename)
        tokens = Shellwords.split(header)
        output = output_path_from_header(tokens)
        relative_output = !output.nil? && Pathname.new(output).cleanpath.to_s != filename
        tokens.grep(/\.in\z/).filter_map do |path|
          manifest_for_header_path(path, File.dirname(filename), relative_output)
        end
      rescue ArgumentError
        []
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
