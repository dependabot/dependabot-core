# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/dependency_graphers"
require "dependabot/dependency_graphers/base"
require "dependabot/bun/file_parser"
require "dependabot/bun/file_parser/bun_lock"
require "dependabot/bun/bun_package_manager"

module Dependabot
  module Bun
    class DependencyGrapher < Dependabot::DependencyGraphers::Base
      extend T::Sig

      require_relative "dependency_grapher/lockfile_generator"

      sig { override.returns(Dependabot::DependencyFile) }
      def relevant_dependency_file
        return package_json if @ephemeral_lockfile_generated

        lockfile || package_json
      end

      sig { override.void }
      def prepare!
        file_parser.dealias_packages!
        if lockfile.nil?
          Dependabot.logger.info("No bun.lock found, generating ephemeral lockfile for dependency graphing")
          generate_ephemeral_lockfile!
        end
        super

        # The parser combines packages by name, but a snapshot needs a PURL for every installed version.
        @dependencies = @dependencies.flat_map { |dep| dep.metadata_dependencies(:all_versions) || [dep] }
      end

      private

      sig { override.returns(T::Hash[String, Dependabot::Dependency]) }
      def dependencies_by_name
        @dependencies_by_name ||= T.let(
          @dependencies.to_h { |dep| ["#{dep.name}@#{dep.version}", dep] },
          T.nilable(T::Hash[String, Dependabot::Dependency])
        )
      end

      sig { override.params(dependency: Dependabot::Dependency).returns(T::Array[String]) }
      def fetch_subdependencies(dependency)
        package_relationships.fetch("#{dependency.name}@#{dependency.version}", [])
      end

      sig { override.params(_dependency: Dependabot::Dependency).returns(String) }
      def purl_pkg_for(_dependency)
        "npm"
      end

      sig { override.params(dependency: Dependabot::Dependency).returns(String) }
      def purl_name_for(dependency)
        dependency.name.sub(/^@/, "%40")
      end

      sig { void }
      def generate_ephemeral_lockfile!
        generator = LockfileGenerator.new(
          dependency_files: dependency_files,
          credentials: file_parser.credentials
        )

        ephemeral_lockfile = generator.generate
        inject_ephemeral_lockfile(ephemeral_lockfile)
        @ephemeral_lockfile_generated = T.let(true, T.nilable(T::Boolean))

        Dependabot.logger.info("Successfully generated ephemeral bun.lock for dependency graphing")
      rescue StandardError => e
        errored_fetching_subdependencies!
        @subdependency_error = e
        Dependabot.logger.warn(
          "Failed to generate ephemeral bun.lock: #{e.message}. " \
          "Dependency versions may not be resolved."
        )
      end

      sig { params(ephemeral_lockfile: Dependabot::DependencyFile).void }
      def inject_ephemeral_lockfile(ephemeral_lockfile)
        dependency_files << ephemeral_lockfile
        remove_instance_variable(:@lockfile) if instance_variable_defined?(:@lockfile)
      end

      sig { returns(Dependabot::DependencyFile) }
      def package_json
        return T.must(@package_json) if defined?(@package_json)

        T.must(
          @package_json = T.let(
            T.must(dependency_files.find { |f| f.name.end_with?("package.json") }),
            T.nilable(Dependabot::DependencyFile)
          )
        )
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def lockfile
        return @lockfile if defined?(@lockfile)

        @lockfile = T.let(
          dependency_files.find { |f| f.name.end_with?(BunPackageManager::LOCKFILE_NAME) },
          T.nilable(Dependabot::DependencyFile)
        )
      end

      sig { returns(T::Hash[String, T::Array[String]]) }
      def package_relationships
        @package_relationships ||= T.let(
          fetch_package_relationships,
          T.nilable(T::Hash[String, T::Array[String]])
        )
      end

      sig { returns(T::Hash[String, T::Array[String]]) }
      def fetch_package_relationships
        return {} unless lockfile

        packages = FileParser::BunLock.new(T.must(lockfile)).records
        return {} unless packages

        packages.each_with_object(T.let({}, T::Hash[String, T::Array[String]])) do |(path, record), rels|
          next unless record.graph_compatible?

          children = record.dependency_names.filter_map do |name|
            child = packages[FileParser::BunLock.child_path(packages, path, name)]
            "#{child.name}@#{child.version}" if child&.version
          end
          next if children.empty?

          key = "#{record.name}@#{record.version}"
          rels[key] = rels.fetch(key, []) | children
        end
      end
    end
  end
end

Dependabot::DependencyGraphers.register("bun", Dependabot::Bun::DependencyGrapher)
