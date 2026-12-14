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

      sig { params(file: Dependabot::DependencyFile).returns(T.nilable(Dependabot::DependencyFile)) }
      def unambiguous_manifest_for_lockfile(file)
        return unless requirements_in_files.any? && file.name.end_with?(".txt")

        header = compile_header(file)
        return manifest_for_lockfile_name(file.name) unless header
        return unless Shellwords.split(header).grep(/\.in\z/).one?

        manifests = manifests_from_header(header, File.dirname(file.name))
        manifests.first if manifests.one?
      rescue ArgumentError
        nil
      end

      private

      sig { params(file: Dependabot::DependencyFile).returns(T::Array[Dependabot::DependencyFile]) }
      def known_manifests_for_lockfile(file)
        return [] unless requirements_in_files.any? && file.name.end_with?(".txt")

        header = compile_header(file)
        return [manifest_for_lockfile_name(file.name)].compact unless header

        manifests_from_header(header, File.dirname(file.name))
      end

      sig { returns(T::Array[DependencyFile]) }
      attr_reader :requirements_in_files

      sig { params(file: Dependabot::DependencyFile).returns(T.nilable(String)) }
      def compile_header(file)
        filename = Regexp.union(file.name, File.basename(file.name))
        output_option = %r{--output-file[= \t]+["']?(?:\./)?#{filename}["']?(?=[ \t\r\n]|\z)}
        file.content&.match(/^[ \t]*\#[^\r\n]*#{output_option}[^\r\n]*/)&.to_s
      end

      sig { params(header: String, directory: String).returns(T::Array[Dependabot::DependencyFile]) }
      def manifests_from_header(header, directory)
        input_paths = Shellwords.split(header).grep(/\.in\z/).flat_map do |path|
          [path, File.join(directory, path)].map { |input| Pathname.new(input).cleanpath.to_s }
        end
        requirements_in_files.select { |file| input_paths.include?(file.name) }
      rescue ArgumentError
        []
      end

      sig { params(lockfile_name: String).returns(T.nilable(Dependabot::DependencyFile)) }
      def manifest_for_lockfile_name(lockfile_name)
        basename = lockfile_name.gsub(/\.txt$/, "")
        requirements_in_files.find { |f| f.name == basename + ".in" }
      end
    end
  end
end
