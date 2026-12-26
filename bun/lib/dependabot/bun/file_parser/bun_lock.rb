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

        ANCESTOR = %r{\A(?:\.\./)+bun\.lock\z}
        DIST_TAG = /\A(?!v\d)(?:[a-z][\w.-]*)?\z/i
        DEVELOPMENT_SECTION = "devDependencies"
        WORKSPACE_SECTIONS = T.let(
          [DEVELOPMENT_SECTION, *Record::DEPENDENCY_SECTIONS].freeze, T::Array[String]
        )

        sig { params(files: T::Array[DependencyFile]).returns(T.nilable(DependencyFile)) }
        def self.root(files)
          files.find { |file| file.name == "bun.lock" } ||
            files.find { |file| file.name.start_with?("../") && new(file).workspace_member? }
        end

        sig { returns(T::Boolean) }
        def workspace_member?
          @dependency_file.name.match?(ANCESTOR) && !workspace_name("package.json").nil?
        end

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

        # Yields each dependency of each package, and the path of the copy that Bun installs for it.
        sig do
          params(
            records: T::Hash[String, Record],
            block: T.proc.params(consumer: String, name: String, path: String).void
          ).void
        end
        def self.each_requirement(records, &block)
          records.each do |consumer, record|
            next if record.workspace_path

            record.dependency_names_with_peers.each do |name|
              yield consumer, name, child_path(records, consumer, name)
            end
          end
        end

        ConsumerVersions = T.type_alias { T::Hash[[String, String], String] }

        # Track the declaration as well as the consumer. A dependency can be
        # installed under an alias, or two aliases can point to different versions.
        sig { params(records: T::Hash[String, Record], name: String).returns(ConsumerVersions) }
        def self.consumer_versions(records, name)
          versions = T.let({}, ConsumerVersions)
          each_requirement(records) do |consumer, key, path|
            child = records[path]
            version = child.version if child && child.name == name
            versions[[consumer, key]] = version if version
          end
          versions
        end

        # A parent upgrade may let Bun hoist the consumer itself. Only follow
        # edges that still exist, since the upgrade may also remove that branch.
        sig { params(records: T::Hash[String, Record], path: String).returns(T.nilable(String)) }
        def self.consumer_path(records, path)
          return path if records.key?(path)

          names = package_names(path)
          current = T.must(names.shift)
          names.each do |name|
            return nil unless records[current]&.dependency_requirement(name)

            current = child_path(records, current, name)
          end
          current if records.key?(current)
        end

        # The names along a path. A scoped name has a slash of its own.
        sig { params(path: String).returns(T::Array[String]) }
        def self.package_names(path)
          segments = path.split("/")
          names = T.let([], T::Array[String])
          while (segment = segments.shift)
            names << (segment.start_with?("@") ? "#{segment}/#{segments.shift}" : segment)
          end
          names
        end
        private_class_method :package_names

        # Every installed version of a package, at any path.
        sig { params(name: String).returns(T::Array[String]) }
        def versions(name)
          (records || {}).values.filter_map { |record| record.version if record.name == name }.uniq.sort
        end

        # The versions of a package that the workspaces declare, under its own name or an alias.
        sig { params(name: String).returns(ConsumerVersions) }
        def declared_versions(name)
          versions = T.let({}, ConsumerVersions)
          each_declaration do |workspace, key, _, path|
            record = records&.fetch(path, nil)
            version = record.version if record && record.name == name
            versions[[workspace, key]] = version if version
          end
          versions
        end

        # Yields the path of each workspace, the name and requirement of each
        # dependency it declares, and the path of the copy that Bun installs for it.
        sig do
          params(
            block: T.proc.params(workspace: String, name: String, requirement: String, path: String).void
          ).void
        end
        def each_declaration(&block)
          packages = records || {}
          workspaces.each do |workspace_path, workspace|
            consumer = workspace_path.empty? ? workspace_path : workspace["name"].to_s
            WORKSPACE_SECTIONS.each do |section|
              declared = workspace[section]
              next unless declared.is_a?(Hash)

              declared.each do |raw_name, raw_requirement|
                name = T.cast(raw_name, Object).to_s
                requirement = T.cast(raw_requirement, Object).to_s
                yield workspace_path, name, requirement, BunLock.child_path(packages, consumer, name)
              end
            end
          end
        end

        # Whether its own requirement is all that decides which version of a direct dependency Bun installs.
        sig { params(name: String).returns(T::Boolean) }
        def independent?(name)
          packages = records || {}
          copies = packages.values.count { |record| record.name == name && record.version }
          return true if copies.zero?
          return false if copies > 1 || BunLock.consumer_versions(packages, name).any?
          return false if overrides.any? { |key, _| key.to_s.split(PACKAGE_SEPARATOR).first == name }

          !moves_with_dist_tag?(name)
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

          entries = packages.to_h do |raw_key, value|
            key = T.cast(raw_key, Object)
            raise_invalid!("expected package keys to be strings") unless key.is_a?(String)

            [key, Record.new(T.cast(value, Object), path: @dependency_file.path, context: "packages.#{key}")]
          end
          @records = ancestor? ? member_records(entries) : entries
        end

        # Bun records the manifest's "resolutions" here as well. A key can include a range, such as "name@1".
        sig { returns(T::Hash[Object, Object]) }
        def overrides
          overrides = parsed["overrides"]
          overrides.is_a?(Hash) ? overrides : {}
        end

        # The packages that the overrides refer to, including one that only limits an entry to its dependencies.
        sig { params(entries: T::Hash[Object, Object]).returns(T::Array[String]) }
        def overridden_names(entries = overrides)
          entries.flat_map do |key, value|
            name = key.to_s.split(PACKAGE_SEPARATOR).first.to_s
            value.is_a?(Hash) ? [name, *overridden_names(value)] : [name]
          end.uniq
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
          params(dependency_name: String, _requirement: T.nilable(String), manifest_name: String)
            .returns(T.nilable(Dependabot::Package::NpmLockfileDetails))
        end
        def details(dependency_name, _requirement, manifest_name)
          packages = records
          return unless packages

          workspace = workspace_name(manifest_name)
          path = workspace ? BunLock.child_path(packages, workspace, dependency_name) : dependency_name
          details = packages[path]&.lookup_details
          # Without a version, such as for a Git dependency, a member's manifest is all there is to go by.
          details if details&.version || !ancestor?
        end

        private

        # Bun reads an empty requirement as the "latest" tag, which it looks up again on each install. When
        # it updates a dependency of a workspace member, it also looks up the member's other dist-tags.
        sig { params(name: String).returns(T::Boolean) }
        def moves_with_dist_tag?(name)
          users = T.let([], T::Array[String])
          tagged = T.let([], T::Array[String])
          each_declaration do |workspace, key, requirement, _|
            if key == name
              return true if requirement.empty?

              users << workspace
            elsif !workspace.empty? && requirement.match?(DIST_TAG)
              tagged << workspace
            end
          end
          users.intersect?(tagged)
        end

        sig { returns(T::Boolean) }
        def ancestor?
          @dependency_file.name.start_with?("../")
        end

        # A member-only job must not pick up packages installed exclusively
        # for the root or other workspaces sharing its ancestor lockfile.
        sig { params(entries: T::Hash[String, Record]).returns(T::Hash[String, Record]) }
        def member_records(entries)
          return {} unless workspace_member?

          installed = installed_paths(entries, [workspace_path("package.json")], WORKSPACE_SECTIONS)
          installed.to_h { |path| [path, entries.fetch(path)] }
        end

        # Bun doesn't record which packages only development dependencies need.
        sig { params(entries: T::Hash[String, Record]).returns(T::Set[String]) }
        def development_paths(entries)
          paths = ancestor? ? [workspace_path("package.json")] : workspaces.keys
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

        sig { params(manifest_name: String).returns(T.nilable(String)) }
        def workspace_name(manifest_name)
          name = workspace(manifest_name)&.fetch("name", nil)
          name if name.is_a?(String)
        end

        sig { params(manifest_name: String).returns(T.nilable(Dependabot::Package::NpmPackageJson::ObjectHash)) }
        def workspace(manifest_name)
          return if manifest_name == "package.json" && @dependency_file.name == "bun.lock"

          workspaces[workspace_path(manifest_name)]
        end

        sig { params(manifest_name: String).returns(String) }
        def workspace_path(manifest_name)
          manifest = Pathname.new(@dependency_file.directory).join(manifest_name).dirname
          manifest.relative_path_from(Pathname.new(@dependency_file.path).dirname).to_s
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
