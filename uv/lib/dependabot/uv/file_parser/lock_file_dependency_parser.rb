# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/file_parsers/base/dependency_set"
require "dependabot/uv/lockfile_document"
require "dependabot/uv/name_normaliser"

module Dependabot
  module Uv
    class FileParser < Dependabot::FileParsers::Base
      class LockFileDependencyParser
        extend T::Sig

        sig do
          params(
            lock_files: T::Array[Dependabot::DependencyFile],
            manifest_dependencies: T::Array[Dependabot::Dependency]
          ).void
        end
        def initialize(lock_files:, manifest_dependencies:)
          @lock_files = lock_files
          @manifest_dependencies = manifest_dependencies
          @parsed_lockfiles = T.let(nil, T.nilable(T::Array[LockfileDocument]))
        end

        sig { returns(T::Array[String]) }
        def local_source_names
          parsed_lockfiles.reject(&:package_section_is_object?).flat_map do |document|
            document.graph_packages.filter_map do |package|
              normalize(T.must(package.name)) if package.local_source && package.name
            end
          end.uniq
        end

        sig { returns(Dependabot::FileParsers::Base::DependencySet) }
        def dependencies
          dependency_set = Dependabot::FileParsers::Base::DependencySet.new
          direct_dependencies_by_name = @manifest_dependencies.group_by { |dep| normalize(dep.name) }
          parsed_lockfiles.each do |document|
            add_document_dependencies(dependency_set, document, direct_dependencies_by_name)
          rescue StandardError => e
            Dependabot.logger.warn("Error parsing uv.lock: #{e.message}")
          end
          dependency_set
        end

        private

        sig do
          params(
            dependency_set: Dependabot::FileParsers::Base::DependencySet,
            document: LockfileDocument,
            direct_dependencies_by_name: T::Hash[String, T::Array[Dependabot::Dependency]]
          ).void
        end
        def add_document_dependencies(dependency_set, document, direct_dependencies_by_name)
          return if document.package_section_is_object?

          direct_runtime_names, direct_development_names = document.direct_dependency_names
          direct_names = (direct_runtime_names + direct_development_names + direct_dependencies_by_name.keys)
                         .map { |name| normalize(name) }.uniq
          local_names = document.graph_packages.filter_map do |package|
            normalize(T.must(package.name)) if package.local_source && package.name
          end

          document.each_dependency do |package|
            name = normalize(package.name)
            next if local_names.include?(name)

            if direct_names.include?(name)
              add_direct_dependencies(dependency_set, direct_dependencies_by_name[name], package)
              # The manifest parser can omit a declared dependency when its environment marker
              # cannot be updated safely. Do not reintroduce that lockfile entry as transitive.
              next
            end

            dependency_set << Dependency.new(
              name: name,
              version: package.version,
              requirements: [],
              package_manager: "uv"
            )
          end
        end

        sig do
          params(
            dependency_set: Dependabot::FileParsers::Base::DependencySet,
            direct_dependencies: T.nilable(T::Array[Dependabot::Dependency]),
            package: LockfileDocument::LockedPackage
          ).void
        end
        def add_direct_dependencies(dependency_set, direct_dependencies, package)
          Array(direct_dependencies).each do |direct_dependency|
            dependency_set << Dependency.new(
              name: direct_dependency.name,
              version: package.version,
              requirements: direct_dependency.requirements,
              package_manager: "uv",
              metadata: direct_dependency.metadata
            )
          end
        end

        sig { returns(T::Array[LockfileDocument]) }
        def parsed_lockfiles
          @parsed_lockfiles ||= T.let(
            @lock_files.filter_map do |file|
              document = LockfileDocument.from_file(file)
              document.graph_packages unless document.package_section_is_object?
              document
            rescue StandardError => e
              Dependabot.logger.warn("Error parsing uv.lock: #{e.message}")
              nil
            end,
            T.nilable(T::Array[LockfileDocument])
          )
          @parsed_lockfiles
        end

        sig { params(name: String).returns(String) }
        def normalize(name)
          NameNormaliser.normalise(name)
        end
      end
    end
  end
end
