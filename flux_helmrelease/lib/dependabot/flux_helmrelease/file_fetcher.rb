# typed: strong
# frozen_string_literal: true

require "pathname"
require "sorbet-runtime"

require "dependabot/file_fetchers"
require "dependabot/file_fetchers/base"

module Dependabot
  module FluxHelmrelease
    class FileFetcher < Dependabot::FileFetchers::Base
      extend T::Sig

      YAML_FILENAME = /\.ya?ml\z/i
      FLUX_KIND = /^\s*kind:\s*["']?(?:HelmRelease|HelmRepository|OCIRepository)["']?\s*(?:#.*)?$/
      HELM_RELEASE_KIND = /^\s*kind:\s*["']?HelmRelease["']?\s*(?:#.*)?$/

      # GitOps repos usually spread manifests over a deep tree (e.g.
      # clusters/production/apps/podinfo/release.yaml), with the
      # HelmRepository a release points at living in a different directory,
      # so we search the whole tree below the configured directory. The depth
      # limit guards against pathological repositories.
      MAX_DEPTH = 10

      sig { override.params(filenames: T::Array[String]).returns(T::Boolean) }
      def self.required_files_in?(filenames)
        filenames.any? { |name| name.match?(YAML_FILENAME) }
      end

      sig { override.returns(String) }
      def self.required_files_message
        "Repo must contain a Flux HelmRelease manifest."
      end

      sig { override.returns(T::Array[DependencyFile]) }
      def fetch_files
        unless allow_beta_ecosystems?
          raise Dependabot::DependencyFileNotFound.new(
            nil,
            "Flux HelmRelease support is currently in beta. Set ALLOW_BETA_ECOSYSTEMS=true to enable it."
          )
        end

        return flux_files if flux_files.any? { |file| T.must(file.content).match?(HELM_RELEASE_KIND) }

        raise Dependabot::DependencyFileNotFound.new(nil, self.class.required_files_message)
      end

      private

      sig { returns(T::Array[DependencyFile]) }
      def flux_files
        @flux_files ||= T.let(
          yaml_files_in(".", 0).select do |file|
            content = T.must(file.content)
            content.valid_encoding? && content.match?(FLUX_KIND)
          end,
          T.nilable(T::Array[DependencyFile])
        )
      end

      sig { params(dir: String, depth: Integer).returns(T::Array[DependencyFile]) }
      def yaml_files_in(dir, depth)
        entries = repo_contents(dir: dir, raise_errors: false)

        files = entries
                .select { |entry| entry.type == "file" && entry.name.match?(YAML_FILENAME) }
                .map { |entry| fetch_file_from_host(relative_path(dir, entry.name)) }
        return files if depth >= MAX_DEPTH

        entries
          .select { |entry| entry.type == "dir" && !entry.name.start_with?(".") }
          .each { |entry| files += yaml_files_in(relative_path(dir, entry.name), depth + 1) }

        files
      end

      sig { params(dir: String, name: String).returns(String) }
      def relative_path(dir, name)
        Pathname.new(File.join(dir, name)).cleanpath.to_path
      end
    end
  end
end

Dependabot::FileFetchers.register("flux_helmrelease", Dependabot::FluxHelmrelease::FileFetcher)
