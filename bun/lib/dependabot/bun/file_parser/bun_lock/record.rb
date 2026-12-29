# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/bun/file_parser/bun_lock"
require "dependabot/package/npm_lockfile_details"

module Dependabot
  module Bun
    class FileParser < Dependabot::FileParsers::Base
      class BunLock
        class Record
          extend T::Sig

          DEPENDENCY_SECTIONS = %w(dependencies optionalDependencies peerDependencies).freeze
          WORKSPACE_PROTOCOL = "workspace:"

          sig { params(data: Object, path: String, context: String).void }
          def initialize(data, path:, context:)
            @data = data
            @path = path
            @context = context
            @entry = T.let(nil, T.nilable(T::Array[Object]))
          end

          sig { returns(T::Boolean) }
          def graph_compatible?
            data = @data
            data.is_a?(Array) && T.cast(data.first, Object).is_a?(String)
          end

          sig { returns(String) }
          def name
            name = package_parts.first
            invalid!("#{@context}[0] must contain a package name") unless name

            name
          end

          sig { returns(T.nilable(String)) }
          def version
            Version.semver_for(package_resolution)&.to_s
          end

          sig { returns(Dependabot::Package::NpmLockfileDetails) }
          def lookup_details
            semver = version
            Dependabot::Package::NpmLockfileDetails.new(
              version: semver,
              resolution: semver ? nil : package_resolution
            )
          end

          sig { returns(T.nilable(String)) }
          def workspace_path
            resolution = package_resolution
            resolution.delete_prefix(WORKSPACE_PROTOCOL) if resolution&.start_with?(WORKSPACE_PROTOCOL)
          end

          sig { returns(T::Array[String]) }
          def dependency_names
            names_for("dependencies") | names_for("optionalDependencies")
          end

          sig { returns(T::Array[String]) }
          def peer_dependency_names
            names_for("peerDependencies")
          end

          sig { returns(T::Array[String]) }
          def dependency_names_with_peers
            dependency_names | peer_dependency_names
          end

          sig { params(name: String).returns(T.nilable(String)) }
          def dependency_requirement(name)
            DEPENDENCY_SECTIONS.each do |section|
              requirement = dependencies_for(section)[name]
              return requirement if requirement.is_a?(String)
            end
            nil
          end

          private

          sig { params(section: String).returns(T::Hash[Object, Object]) }
          def dependencies_for(section)
            # Only registry packages have a registry in front of their details.
            details = entry[1].is_a?(Hash) ? entry[1] : entry[2]
            return {} if details.nil?

            invalid!("#{@context} details must be an object") unless details.is_a?(Hash)
            dependencies = T.cast(details[section], Object)
            return {} if dependencies.nil?

            invalid!("#{@context}.#{section} must be an object") unless dependencies.is_a?(Hash)
            dependencies
          end

          sig { params(section: String).returns(T::Array[String]) }
          def names_for(section)
            dependencies_for(section).keys.map do |child|
              invalid!("#{@context}.#{section} keys must be strings") unless child.is_a?(String)

              child
            end
          end

          sig { returns(T::Array[Object]) }
          def entry
            return @entry if @entry

            data = @data
            invalid!("#{@context} must be an array") unless data.is_a?(Array)
            @entry = data.map { |value| T.cast(value, Object) }
          end

          sig { returns(String) }
          def resolution_label
            label = entry.first
            invalid!("#{@context}[0] must be a string") unless label.is_a?(String)

            label
          end

          sig { returns(T.nilable(String)) }
          def package_resolution
            package_parts[1]
          end

          sig { returns(T::Array[String]) }
          def package_parts
            resolution_label.split(PACKAGE_SEPARATOR, 2)
          end

          sig { params(message: String).returns(T.noreturn) }
          def invalid!(message)
            raise DependencyFileNotParseable.new(@path, "Invalid bun.lock file: #{message}")
          end
        end
      end
    end
  end
end
