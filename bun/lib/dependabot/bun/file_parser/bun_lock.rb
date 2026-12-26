# typed: strong
# frozen_string_literal: true

require "yaml"
require "dependabot/errors"
require "dependabot/bun/file_parser"
require "dependabot/bun/bun_package_manager"
require "dependabot/bun/helpers"
require "sorbet-runtime"

module Dependabot
  module Bun
    class FileParser < Dependabot::FileParsers::Base
      class BunLock
        extend T::Sig

        require_relative "bun_lock/record"

        DEVELOPMENT_SECTION = "devDependencies"

        # Bun stores a nested copy under the path of its consumer. Walk back
        # towards the root for hoisted dependencies, including scoped names.
        sig { params(records: T::Hash[String, Record], path: String, name: String).returns(String) }
        def self.child_path(records, path, name)
          until path.empty?
            key = "#{path}/#{name}"
            return key if records.key?(key)

            path = path.rpartition("/").first
            path = path.rpartition("/").first if path.split("/").last&.start_with?("@")
          end
          name
        end

        sig { params(dependency_file: DependencyFile).void }
        def initialize(dependency_file)
          @dependency_file = dependency_file
          @parsed = T.let(nil, T.nilable(T::Hash[Object, Object]))
          @records = T.let(nil, T.nilable(T::Hash[String, Record]))
        end

        sig { returns(T::Hash[Object, Object]) }
        def parsed
          @parsed ||= begin
            content = parse_document
            version = content["lockfileVersion"]
            raise_invalid!("expected 'lockfileVersion' to be an integer") unless version.is_a?(Integer)
            raise_invalid!("expected 'lockfileVersion' to be >= 0") unless version >= 0
            raise_unsupported_lockfile_version!(version) if
              version > BunPackageManager::MAX_SUPPORTED_LOCKFILE_VERSION

            # configVersion was introduced in Bun v1.3.2 to control install behavior.
            # When present, it must be preserved or Bun will use different install defaults.
            # See https://bun.sh/blog/bun-v1.3.2#lockfile-configversion-stabilizes-install-defaults
            if content.key?("configVersion")
              config_version = content["configVersion"]
              unless config_version.is_a?(Integer) && config_version >= 0
                raise_invalid!("expected 'configVersion' to be a non-negative integer")
              end
            end

            content
          end
        end
        private :parsed

        sig { returns(T.nilable(T::Hash[String, Record])) }
        def records
          return @records if @records

          packages = parsed["packages"]
          return unless packages.is_a?(Hash)

          @records = packages.to_h do |raw_key, value|
            key = T.cast(raw_key, Object)
            raise_invalid!("expected package keys to be strings") unless key.is_a?(String)

            [key, Record.new(T.cast(value, Object), path: @dependency_file.path, context: "packages.#{key}")]
          end
        end

        sig { returns(Dependabot::FileParsers::Base::DependencySet) }
        def dependencies
          dependency_set = Dependabot::FileParsers::Base::DependencySet.new

          # bun.lock v0 format:
          # https://github.com/oven-sh/bun/blob/c130df6c589fdf28f9f3c7f23ed9901140bc9349/src/install/bun.lock.zig#L595-L605

          packages = records
          raise_invalid!("expected 'packages' to be an object") unless packages

          development = development_paths(packages)
          packages.each do |path, record|
            name = record.name
            next if name.empty?

            semver = record.version
            next unless semver

            dependency_set << Dependency.new(
              name: name,
              version: semver,
              package_manager: "bun",
              requirements: [],
              subdependency_metadata: [{ production: !development.include?(path) }]
            )
          end

          dependency_set
        end

        sig do
          params(dependency_name: String, _requirement: T.nilable(String), _manifest_name: String)
            .returns(T.nilable(Dependabot::Package::NpmLockfileDetails))
        end
        def details(dependency_name, _requirement, _manifest_name)
          records&.[](dependency_name)&.lookup_details
        end

        private

        # Bun doesn't record which packages only development dependencies need.
        sig { params(entries: T::Hash[String, Record]).returns(T::Set[String]) }
        def development_paths(entries)
          paths = workspaces.keys
          installed_paths(entries, paths, [DEVELOPMENT_SECTION]) -
            installed_paths(entries, paths, Record::DEPENDENCY_SECTIONS)
        end

        # Follows the dependencies of some workspaces through packages and other workspaces.
        sig do
          params(entries: T::Hash[String, Record], paths: T::Array[String], sections: T::Array[String])
            .returns(T::Set[String])
        end
        def installed_paths(entries, paths, sections)
          installed = T.let(Set.new, T::Set[String])
          pending = paths.flat_map { |path| workspace_dependencies(entries, path, sections) }
          while (path = pending.shift)
            record = entries[path]
            next unless record && installed.add?(path)

            workspace = record.workspace_path
            pending.concat(
              if workspace
                workspace_dependencies(entries, workspace, Record::DEPENDENCY_SECTIONS)
              else
                record.dependency_names_with_peers.map { |name| BunLock.child_path(entries, path, name) }
              end
            )
          end
          installed
        end

        sig do
          params(entries: T::Hash[String, Record], path: String, sections: T::Array[String]).returns(T::Array[String])
        end
        def workspace_dependencies(entries, path, sections)
          workspace = workspaces.fetch(path, {})
          names = sections.flat_map do |section|
            declared = workspace[section]
            declared.is_a?(Hash) ? declared.keys.grep(String) : []
          end
          names.map { |name| BunLock.child_path(entries, path.empty? ? path : workspace["name"].to_s, name) }
        end

        sig { returns(T::Hash[String, Dependabot::Package::NpmPackageJson::ObjectHash]) }
        def workspaces
          entries = T.let({}, T::Hash[String, Dependabot::Package::NpmPackageJson::ObjectHash])
          parsed_workspaces = parsed["workspaces"]
          return entries unless parsed_workspaces.is_a?(Hash)

          parsed_workspaces.each do |raw_path, raw_entry|
            path = T.cast(raw_path, Object)
            entry = T.cast(raw_entry, Object)
            entries[path] = entry if path.is_a?(String) && entry.is_a?(Hash)
          end
          entries
        end

        sig { returns(T::Hash[Object, Object]) }
        def parse_document
          # Since bun.lock is a JSONC file, which is a subset of YAML, we can use YAML to parse it
          content = T.cast(YAML.load(T.must(@dependency_file.content)), Object)
          raise_invalid!("expected to be an object") unless content.is_a?(Hash)

          content.to_h { |key, value| [T.cast(key, Object), T.cast(value, Object)] }
        rescue Psych::SyntaxError => e
          raise_invalid!("malformed JSONC at line #{e.line}, column #{e.column}")
        end

        sig { params(message: String).returns(T.noreturn) }
        def raise_invalid!(message)
          raise Dependabot::DependencyFileNotParseable.new(@dependency_file.path, "Invalid bun.lock file: #{message}")
        end

        # The lockfile is well-formed and we can read it, but the bun binary we shell out to cannot.
        # Without this, bun discards the lockfile it failed to parse, re-resolves from scratch and
        # writes a downgraded lockfile back, all while exiting successfully.
        sig { params(version: Integer).returns(T.noreturn) }
        def raise_unsupported_lockfile_version!(version)
          raise Dependabot::DependencyFileNotSupported,
                "Unsupported bun.lock 'lockfileVersion' #{version} in #{@dependency_file.path}. " \
                "The bun version Dependabot runs supports up to " \
                "#{BunPackageManager::MAX_SUPPORTED_LOCKFILE_VERSION}."
        end
      end
    end
  end
end
