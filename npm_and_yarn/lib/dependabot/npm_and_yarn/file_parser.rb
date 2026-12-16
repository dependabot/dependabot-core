# typed: strict
# frozen_string_literal: true

# See https://docs.npmjs.com/files/package.json for package.json format docs.

require "cgi/escape"
require "dependabot/dependency"
require "dependabot/package/npm_lockfile_details"
require "dependabot/package/npm_package_json"
require "dependabot/file_parsers"
require "dependabot/file_parsers/base"
require "dependabot/shared_helpers"
require "dependabot/npm_and_yarn/helpers"
require "dependabot/npm_and_yarn/native_helpers"
require "dependabot/npm_and_yarn/version"
require "dependabot/npm_and_yarn/requirement"
require "dependabot/npm_and_yarn/package_manager"
require "dependabot/npm_and_yarn/registry_parser"
require "dependabot/git_metadata_fetcher"
require "dependabot/git_commit_checker"
require "dependabot/errors"
require "sorbet-runtime"

module Dependabot
  module NpmAndYarn
    class FileParser < Dependabot::FileParsers::Base # rubocop:disable Metrics/ClassLength
      extend T::Sig

      require "dependabot/file_parsers/base/dependency_set"
      require_relative "file_parser/lockfile_parser"

      DEPENDENCY_TYPES = %w(dependencies devDependencies optionalDependencies).freeze
      GIT_URL_REGEX = %r{
        (?<git_prefix>^|^git.*?|^github:|^bitbucket:|^gitlab:|github\.com/)
        (?<username>[a-z0-9-]+)/
        (?<repo>[a-z0-9_.-]+)
        (
          (?:\#semver:(?<semver>.+))|
          (?:\#(?=[\^~=<>*])(?<semver>.+))|
          (?:\#(?<ref>.+))
        )?$
      }ix

      sig do
        params(
          json: T::Hash[String, T.untyped],
          _block: T.proc.params(arg0: String, arg1: String, arg2: String).void
        )
          .void
      end
      def self.each_dependency(json, &_block)
        DEPENDENCY_TYPES.each do |type|
          deps = json[type] || {}
          deps.each do |name, requirement|
            yield(name, requirement, type)
          end
        end
      end

      sig { override.returns(T::Array[Dependency]) }
      def parse
        Helpers.dependency_files = dependency_files
        locked = lockfile_dependencies
        dependency_set = DependencySet.new
        dependency_set += manifest_dependencies
        dependency_set += locked
        dependency_set += workspace_catalog_dependencies if pnpm_workspace_yml

        dependencies = Helpers.dependencies_with_all_versions_metadata(dependency_set)

        dependencies.filter_map { |dep| without_support_file_requirements(dep, locked) }.reject do |dep|
          reqs = dep.requirements

          # TODO: Currently, Dependabot can't handle dependencies that have both
          # a git source *and* a non-git source. Fix that!
          git_reqs = reqs.select { |r| r.source_string("type") == "git" }
          next false if git_reqs.none?
          next true if git_reqs.map(&:source).uniq.count > 1

          dep.requirements.any? { |r| r.source_string("type") != "git" }
        end
      end

      sig { returns(Ecosystem) }
      def ecosystem
        Helpers.dependency_files = dependency_files
        @ecosystem ||= T.let(
          begin
            package_manager = package_manager_helper.package_manager
            npm_selector = if package_manager.name == NpmPackageManager::NAME
                             package_manager_helper.setup(package_manager.name)
                             Helpers.npm_version_selector
                           end
            Helpers.register_npm_version_selector(package_json.directory, npm_selector)

            Ecosystem.new(
              name: ECOSYSTEM,
              package_manager: package_manager,
              language: package_manager_helper.language
            )
          end,
          T.nilable(Ecosystem)
        )
      end

      private

      sig { returns(PackageManagerHelper) }
      def package_manager_helper
        @package_manager_helper ||= T.let(
          PackageManagerHelper.new(
            package_json_document.package_manager_config,
            lockfiles,
            registry_config_files,
            credentials
          ),
          T.nilable(PackageManagerHelper)
        )
      end

      sig { returns(T::Hash[Symbol, T.nilable(Dependabot::DependencyFile)]) }
      def lockfiles
        {
          npm: shrinkwrap || package_lock,
          yarn: yarn_lock,
          pnpm: pnpm_lock
        }
      end

      sig { returns(T::Hash[Symbol, T.nilable(Dependabot::DependencyFile)]) }
      def registry_config_files
        {
          npmrc: npmrc,
          yarnrc: yarnrc,
          yarnrc_yml: yarnrc_yml
        }
      end

      sig { returns(Dependabot::Package::NpmPackageJson) }
      def package_json_document
        Dependabot::Package::NpmPackageJson.from_file(package_json)
      rescue JSON::ParserError
        raise Dependabot::DependencyFileNotParseable, package_json.path
      end

      sig { returns(Dependabot::DependencyFile) }
      def package_json
        # Declare the instance variable with T.let and the correct type
        @package_json ||= T.let(
          T.must(dependency_files.find { |f| f.name == MANIFEST_FILENAME }),
          T.nilable(Dependabot::DependencyFile)
        )
      end

      # Only the source-root shrinkwrap shadows the root package-lock.json; nested (e.g. Lerna package) ones don't
      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def shrinkwrap
        @shrinkwrap ||= T.let(
          dependency_files.find { |f| f.name == NpmPackageManager::SHRINKWRAP_LOCKFILE_NAME },
          T.nilable(Dependabot::DependencyFile)
        )
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def package_lock
        @package_lock ||= T.let(
          dependency_files.find do |f|
            f.name.end_with?(NpmPackageManager::LOCKFILE_NAME)
          end,
          T.nilable(Dependabot::DependencyFile)
        )
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def yarn_lock
        @yarn_lock ||= T.let(
          dependency_files.find do |f|
            f.name.end_with?(YarnPackageManager::LOCKFILE_NAME)
          end,
          T.nilable(Dependabot::DependencyFile)
        )
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def pnpm_lock
        @pnpm_lock ||= T.let(
          dependency_files.find do |f|
            f.name.end_with?(PNPMPackageManager::LOCKFILE_NAME)
          end,
          T.nilable(Dependabot::DependencyFile)
        )
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def pnpm_workspace_yml
        @pnpm_workspace_yml ||= T.let(
          dependency_files.find do |f|
            f.name.end_with?(PNPMPackageManager::PNPM_WS_YML_FILENAME)
          end,
          T.nilable(Dependabot::DependencyFile)
        )
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def npmrc
        @npmrc ||= T.let(
          dependency_files.find do |f|
            f.name.end_with?(NpmPackageManager::RC_FILENAME)
          end,
          T.nilable(Dependabot::DependencyFile)
        )
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def yarnrc
        @yarnrc ||= T.let(
          dependency_files.find do |f|
            f.name.end_with?(YarnPackageManager::RC_FILENAME)
          end,
          T.nilable(Dependabot::DependencyFile)
        )
      end

      sig { returns(T.nilable(DependencyFile)) }
      def yarnrc_yml
        @yarnrc_yml ||= T.let(
          dependency_files.find do |f|
            f.name.end_with?(YarnPackageManager::RC_YML_FILENAME)
          end,
          T.nilable(Dependabot::DependencyFile)
        )
      end

      sig { returns(Dependabot::FileParsers::Base::DependencySet) }
      def manifest_dependencies
        dependency_set = DependencySet.new

        package_files.each do |file|
          manifest = Dependabot::Package::NpmPackageJson.from_file(file)

          # TODO: Currently, Dependabot can't handle flat dependency files
          # (and will error at the FileUpdater stage, because the
          # UpdateChecker doesn't take account of flat resolution).
          next if manifest.flat?

          manifest.each_dependency do |name, requirement, type|
            # Skip dependencies using Yarn workspace cross-references as requirements
            next if requirement.start_with?("workspace:", "catalog:")

            requirement = "*" if requirement == ""

            name, requirement = dealias_package(name, requirement) if dealias_packages?

            dep = build_dependency(
              file: file, type: type, name: name, requirement: requirement
            )
            dependency_set << dep if dep
          end
        end

        dependency_set
      end

      sig { returns(Dependabot::FileParsers::Base::DependencySet) }
      def workspace_catalog_dependencies
        dependency_set = DependencySet.new
        workspace_config = YAML.safe_load(pnpm_workspace_content_with_string_catalog_keys, aliases: true)
        catalog_dependency_types = workspace_catalog_dependency_types

        workspace_config["catalog"]&.each do |name, version|
          add_workspace_catalog_dependency(
            dependency_set: dependency_set,
            catalog: "default",
            name: name,
            version: version,
            catalog_dependency_types: catalog_dependency_types
          )
        end

        workspace_config["catalogs"]&.each do |catalog, group_dependencies|
          group_dependencies.each do |name, version|
            add_workspace_catalog_dependency(
              dependency_set: dependency_set,
              catalog: catalog.to_s,
              name: name,
              version: version,
              catalog_dependency_types: catalog_dependency_types
            )
          end
        end

        dependency_set
      end

      sig { returns(String) }
      def pnpm_workspace_content_with_string_catalog_keys
        content = T.must(pnpm_workspace_yml&.content)
        document = Psych.parse(content)
        return content unless document&.root.is_a?(Psych::Nodes::Mapping)

        anchors = pnpm_workspace_yaml_anchors(document)
        catalogs = pnpm_catalogs_node(document.root)
        return content unless catalogs

        pnpm_catalog_name_nodes(catalogs, anchors).each do |catalog|
          next unless catalog.is_a?(Psych::Nodes::Scalar)

          catalog.plain = false
          catalog.quoted = true
          catalog.style = Psych::Nodes::Scalar::DOUBLE_QUOTED
        end

        stream = Psych::Nodes::Stream.new
        stream.children << document
        stream.to_yaml
      end

      sig do
        params(document: Psych::Nodes::Document)
          .returns(T::Hash[String, Psych::Nodes::Node])
      end
      def pnpm_workspace_yaml_anchors(document)
        T.let({}, T::Hash[String, Psych::Nodes::Node]).tap do |anchors|
          document.root.each do |node|
            next unless node.is_a?(Psych::Nodes::Mapping) || node.is_a?(Psych::Nodes::Sequence)
            next unless node.anchor

            anchors[node.anchor] = node
          end
        end
      end

      sig { params(root: Psych::Nodes::Mapping).returns(T.nilable(Psych::Nodes::Node)) }
      def pnpm_catalogs_node(root)
        root.children.each_slice(2).filter_map do |key, value|
          value if key.is_a?(Psych::Nodes::Scalar) && key.value == "catalogs"
        end.first
      end

      sig do
        params(
          catalogs: Psych::Nodes::Node,
          anchors: T::Hash[String, Psych::Nodes::Node]
        ).returns(T::Array[Psych::Nodes::Node])
      end
      def pnpm_catalog_name_nodes(catalogs, anchors)
        catalog_nodes = T.let([catalogs], T::Array[Psych::Nodes::Node])
        catalog_keys = T.let([], T::Array[Psych::Nodes::Node])
        visited_nodes = T.let({}.compare_by_identity, T::Hash[Psych::Nodes::Node, T::Boolean])
        until catalog_nodes.empty?
          node = T.must(catalog_nodes.pop)
          next if visited_nodes[node]

          visited_nodes[node] = true
          append_pnpm_catalog_nodes(node, anchors, catalog_nodes, catalog_keys)
        end

        catalog_keys
      end

      sig do
        params(
          node: Psych::Nodes::Node,
          anchors: T::Hash[String, Psych::Nodes::Node],
          pending: T::Array[Psych::Nodes::Node],
          catalog_keys: T::Array[Psych::Nodes::Node]
        ).void
      end
      def append_pnpm_catalog_nodes(node, anchors, pending, catalog_keys)
        case node
        when Psych::Nodes::Alias
          target = anchors[node.anchor]
          pending << target if target
        when Psych::Nodes::Mapping
          node.children.each_slice(2) do |key, value|
            if key.is_a?(Psych::Nodes::Scalar) && key.value == "<<"
              pending << value
            else
              catalog_keys << key
            end
          end
        when Psych::Nodes::Sequence
          pending.concat(node.children)
        end
      end

      sig do
        params(
          dependency_set: Dependabot::FileParsers::Base::DependencySet,
          catalog: String,
          name: String,
          version: String,
          catalog_dependency_types: T::Hash[String, T::Hash[String, String]]
        ).void
      end
      def add_workspace_catalog_dependency(dependency_set:, catalog:, name:, version:, catalog_dependency_types:)
        type = catalog_dependency_types.dig(catalog, name) || "dependencies"
        dep = build_dependency(
          file: T.must(pnpm_workspace_yml), type: type, name: name, requirement: version
        )
        dependency_set << dep if dep
      end

      sig { returns(T::Hash[String, T::Hash[String, String]]) }
      def workspace_catalog_dependency_types
        dependency_types = T.let({}, T::Hash[String, T::Hash[String, String]])

        package_files.reject(&:support_file?).each do |file|
          manifest = Dependabot::Package::NpmPackageJson.from_file(file)
          next if manifest.flat?

          manifest.each_dependency do |name, requirement, type|
            next unless requirement.start_with?("catalog:")

            catalog = requirement.delete_prefix("catalog:")
            catalog = "default" if catalog.empty?
            catalog_types = dependency_types[catalog] ||= {}
            existing_type = catalog_types[name]
            catalog_types[name] = type if existing_type.nil? ||
                                          (existing_type == "devDependencies" && type != "devDependencies")
          end
        end

        dependency_types
      end

      sig { returns(LockfileParser) }
      def lockfile_parser
        @lockfile_parser ||= T.let(
          LockfileParser.new(
            dependency_files: dependency_files,
            dealias_packages: dealias_packages?
          ),
          T.nilable(Dependabot::NpmAndYarn::FileParser::LockfileParser)
        )
      end

      sig { returns(Dependabot::FileParsers::Base::DependencySet) }
      def lockfile_dependencies
        lockfile_parser.parse_set
      end

      sig do
        params(file: DependencyFile, type: String, name: String, requirement: String)
          .returns(T.nilable(Dependency))
      end
      def build_dependency(file:, type:, name:, requirement:)
        lockfile_details = lockfile_parser.lockfile_details(
          dependency_name: name,
          requirement: requirement,
          manifest_name: file.name
        )
        version = version_for(requirement, lockfile_details)
        converted_version = T.let(
          if version.nil?
            nil
          elsif version.is_a?(String)
            version
          else
            Dependabot::Version.new(version)
          end,
          T.nilable(T.any(String, Dependabot::Version))
        )

        return if lockfile_details && !version
        return if ignore_requirement?(requirement)
        return if workspace_package_name?(name, file)

        # TODO: Handle aliased packages:
        # https://github.com/dependabot/dependabot-core/pull/1115
        #
        # Ignore dependencies with an alias in the name
        # Example: "my-fetch-factory@npm:fetch-factory"
        return if aliased_package_name?(name)

        Dependency.new(
          name: name,
          version: converted_version,
          package_manager: ECOSYSTEM,
          requirements: [{
            requirement: requirement_for(requirement),
            file: file.name,
            groups: [type],
            source: source_for(name, requirement, lockfile_details)
          }]
        )
      end

      sig { override.void }
      def check_required_files
        return if get_original_file(MANIFEST_FILENAME)

        raise DependencyFileNotFound.new(
          nil,
          "#{MANIFEST_FILENAME} not found."
        )
      end

      sig { params(requirement: String).returns(T::Boolean) }
      def ignore_requirement?(requirement)
        return true if local_path?(requirement)
        return true if non_git_url?(requirement)

        # TODO: Handle aliased packages:
        # https://github.com/dependabot/dependabot-core/pull/1115
        alias_package?(requirement)
      end

      sig { params(requirement: String).returns(T::Boolean) }
      def local_path?(requirement)
        requirement.start_with?("link:", "file:", "/", "./", "../", "~/")
      end

      sig { params(requirement: String).returns(T::Boolean) }
      def alias_package?(requirement)
        requirement.start_with?("#{NpmPackageManager::NAME}:")
      end

      sig { params(requirement: String).returns(T::Boolean) }
      def non_git_url?(requirement)
        requirement.include?("://") && !git_url?(requirement)
      end

      sig { params(requirement: String).returns(T::Boolean) }
      def git_url?(requirement)
        requirement.match?(GIT_URL_REGEX)
      end

      sig { params(requirement: String).returns(T::Boolean) }
      def git_url_with_semver?(requirement)
        return false unless git_url?(requirement)

        !T.must(requirement.match(GIT_URL_REGEX)).named_captures.fetch("semver").nil?
      end

      sig { params(name: String).returns(T::Boolean) }
      def aliased_package_name?(name)
        name.include?("@#{NpmPackageManager::NAME}:")
      end

      sig { returns(T::Boolean) }
      def dealias_packages?
        options.fetch(:dealias_packages, false) ? true : false
      end

      sig { returns(T::Boolean) }
      def prefer_lockfile_versions_for_git?
        options.fetch(:prefer_lockfile_versions_for_git, false) ? true : false
      end

      # Resolves an aliased manifest entry to its real package name and requirement.
      # Yarn-style: "my-fetch-factory@npm:fetch-factory": "0.0.2"
      # npm-style: "my-fetch-factory": "npm:fetch-factory@0.0.2"
      sig { params(name: String, requirement: String).returns([String, String]) }
      def dealias_package(name, requirement)
        if aliased_package_name?(name)
          real_name = extract_real_name_from_alias_key(name)
          name = real_name if real_name
        elsif alias_package?(requirement)
          parsed = parse_alias_package_requirement(requirement)
          if parsed
            name = T.must(parsed[:name])
            requirement = T.must(parsed[:requirement])
          end
        end

        [name, requirement]
      end

      # npm-style: "npm:fetch-factory@0.0.2" → { name: "fetch-factory", requirement: "0.0.2" }
      # npm-style: "npm:@scope/pkg@^1.0.0" → { name: "@scope/pkg", requirement: "^1.0.0" }
      sig { params(requirement: String).returns(T.nilable(T::Hash[Symbol, String])) }
      def parse_alias_package_requirement(requirement)
        return nil unless requirement.start_with?("#{NpmPackageManager::NAME}:")

        rest = requirement.delete_prefix("#{NpmPackageManager::NAME}:")

        if rest.start_with?("@")
          second_at = rest.index("@", 1)
          if second_at
            { name: rest[0...second_at], requirement: rest[(second_at + 1)..] }
          else
            { name: rest, requirement: "*" }
          end
        else
          at_index = rest.index("@")
          if at_index
            { name: rest[0...at_index], requirement: rest[(at_index + 1)..] }
          else
            { name: rest, requirement: "*" }
          end
        end
      end

      # Yarn-style: "my-fetch-factory@npm:fetch-factory" → "fetch-factory"
      sig { params(name: String).returns(T.nilable(String)) }
      def extract_real_name_from_alias_key(name)
        match = name.match(/@#{NpmPackageManager::NAME}:(.+)$/o)
        return nil unless match

        match[1]
      end

      sig { returns(T::Hash[String, String]) }
      def workspace_package_names_by_file
        @workspace_package_names_by_file ||= T.let(
          package_files.each_with_object({}) do |f, names|
            name = Dependabot::Package::NpmPackageJson.from_file(f).name
            names[f.name] = name if name
          end,
          T.nilable(T::Hash[String, String])
        )
      end

      # A dependency named like a package in the workspace refers to that package, which is not on the registry.
      # A package with the name of one of its own dependencies cannot be referring to itself: npm installs that
      # dependency from the registry like any other.
      sig { params(name: String, file: Dependabot::DependencyFile).returns(T::Boolean) }
      def workspace_package_name?(name, file)
        workspace_package_names_by_file.any? do |file_name, package_name|
          next false unless package_name == name
          next true unless file_name == file.name

          !npm_project?
        end
      end

      sig { returns(T::Boolean) }
      def npm_project?
        package_manager_helper.package_manager.name == NpmPackageManager::NAME
      end

      sig do
        params(requirement: String, lockfile_details: T.nilable(Dependabot::Package::NpmLockfileDetails))
          .returns(T.nilable(T.any(String, Integer, Gem::Version)))
      end
      def version_for(requirement, lockfile_details)
        if git_url_with_semver?(requirement)
          semver_version = lockfile_version_for(lockfile_details)
          return semver_version if semver_version

          git_revision = git_revision_for(lockfile_details)
          version_from_git_revision(requirement, git_revision) || git_revision
        elsif git_url?(requirement)
          if prefer_lockfile_versions_for_git?
            semver_version = lockfile_version_for(lockfile_details)
            return semver_version if semver_version
          end

          git_revision_for(lockfile_details)
        elsif lockfile_details
          lockfile_version_for(lockfile_details)
        else
          exact_version = exact_version_for(requirement)
          return unless exact_version

          semver_version_for(exact_version)
        end
      end

      sig { params(lockfile_details: T.nilable(Dependabot::Package::NpmLockfileDetails)).returns(T.nilable(String)) }
      def git_revision_for(lockfile_details)
        version = lockfile_details&.version
        resolved = lockfile_details&.resolved
        [
          version&.split("#")&.last,
          resolved&.split("#")&.last,
          resolved&.split("/")&.last
        ].find { |str| commit_sha?(str) }
      end

      sig { params(string: T.nilable(String)).returns(T::Boolean) }
      def commit_sha?(string)
        return false unless string.is_a?(String)

        string.match?(/^[0-9a-f]{40}$/)
      end

      sig { params(requirement: String, git_revision: T.nilable(String)).returns(T.nilable(String)) }
      def version_from_git_revision(requirement, git_revision)
        tags =
          Dependabot::GitMetadataFetcher.new(
            url: git_source_for(requirement).fetch(:url),
            credentials: credentials
          ).tags
                                        .select { |t| [t.commit_sha, t.tag_sha].include?(git_revision) }

        tags.each do |t|
          next unless t.name.match?(Dependabot::GitCommitChecker::VERSION_REGEX)

          version = T.must(t.name.match(Dependabot::GitCommitChecker::VERSION_REGEX))
                     .named_captures.fetch("version")
          next unless version_class.correct?(version)

          return version
        end

        nil
      rescue Dependabot::GitDependenciesNotReachable
        nil
      end

      sig do
        params(lockfile_details: T.nilable(Dependabot::Package::NpmLockfileDetails))
          .returns(T.nilable(T.any(String, Integer, Gem::Version)))
      end
      def lockfile_version_for(lockfile_details)
        semver_version_for(lockfile_details&.version)
      end

      sig { params(version: T.nilable(String)).returns(T.nilable(T.any(String, Integer, Gem::Version))) }
      def semver_version_for(version)
        version_class.semver_for(version)
      end

      sig { params(requirement: String).returns(T.nilable(String)) }
      def exact_version_for(requirement)
        req = requirement_class.new(requirement)
        return unless req.exact?

        req.requirements.first.last.to_s
      rescue Gem::Requirement::BadRequirementError
        # If it doesn't parse, it's definitely not exact
      end

      sig do
        params(name: String, requirement: String, lockfile_details: T.nilable(Dependabot::Package::NpmLockfileDetails))
          .returns(T.nilable(T::Hash[Symbol, T.untyped]))
      end
      def source_for(name, requirement, lockfile_details)
        return git_source_for(requirement) if git_url?(requirement)
        return jsr_registry_source if requirement.start_with?("jsr:")

        resolved_url = lockfile_details&.resolved

        resolution = lockfile_details&.resolution
        package_url = resolution&.[](/__archiveUrl=(.+)/, 1)
        resolved_url = CGI.unescape(package_url) if package_url

        return unless resolved_url
        return unless resolved_url.start_with?("http")
        return if resolved_url.match?(/(?<!pkg\.)github/)

        RegistryParser.new(
          resolved_url: resolved_url,
          credentials: credentials
        ).registry_source_for(name)
      end

      sig { params(requirement: String).returns(T.nilable(String)) }
      def requirement_for(requirement)
        return requirement unless git_url?(requirement)

        details = T.must(requirement.match(GIT_URL_REGEX)).named_captures
        details["semver"]
      end

      sig { params(requirement: String).returns(T::Hash[Symbol, T.untyped]) }
      def git_source_for(requirement)
        details = T.must(requirement.match(GIT_URL_REGEX)).named_captures
        prefix = T.must(details.fetch("git_prefix"))

        host = if prefix.include?("git@") || prefix.include?("://")
                 T.must(prefix.split("git@").last)
                  .sub(%r{.*?://}, "")
                  .sub(%r{[:/]$}, "")
                  .split("#").first
               elsif prefix.include?("bitbucket") then "bitbucket.org"
               elsif prefix.include?("gitlab") then "gitlab.com"
               else
                 "github.com"
               end

        {
          type: "git",
          url: "https://#{host}/#{details['username']}/#{details['repo']}",
          branch: nil,
          ref: details["ref"]
        }
      end

      sig { returns(T::Hash[Symbol, T.untyped]) }
      def jsr_registry_source
        { type: "registry", url: NpmAndYarn::Requirement::JSR_REGISTRY }
      end

      # Ignore dependencies defined in support files, since we don't want PRs for those. A dependency that is also
      # defined in a file of this directory is kept, with the requirements of the files that are updated.
      sig do
        params(dep: Dependabot::Dependency, locked: Dependabot::FileParsers::Base::DependencySet)
          .returns(T.nilable(Dependabot::Dependency))
      end
      def without_support_file_requirements(dep, locked)
        support_reqs = dep.requirements.select { |r| support_package_files.any? { |f| f.name == r.file } }
        return dep if support_reqs.none?

        own_reqs = dep.requirements - support_reqs
        return if own_reqs.empty?

        # The versions of the declarations are merged into one, the lowest, which may be the one of a support file
        all_versions = T.cast(dep.metadata[:all_versions], T.nilable(T::Array[Dependabot::Dependency])) || []
        locked_copies = locked.all_versions_for_name(dep.name)
        own_versions = all_versions.filter_map do |version|
          without_support_file_requirements_for_version(version, support_reqs, locked_copies)
        end
        own_version = DependencySet.new(own_versions).dependency_for_name(dep.name)&.version

        Dependency.new(
          name: dep.name,
          version: own_version,
          requirements: own_reqs,
          package_manager: dep.package_manager,
          subdependency_metadata: dep.subdependency_metadata,
          metadata: dep.metadata.merge(all_versions: own_versions)
        )
      end

      sig do
        params(
          version: Dependabot::Dependency,
          support_reqs: T::Array[Dependabot::DependencyRequirement],
          locked_copies: T::Array[Dependabot::Dependency]
        ).returns(T.nilable(Dependabot::Dependency))
      end
      def without_support_file_requirements_for_version(version, support_reqs, locked_copies)
        own_requirements = version.requirements - support_reqs
        return version if own_requirements == version.requirements

        subdependency_metadata = version.subdependency_metadata
        if own_requirements.empty?
          # The lockfile entries of a version are merged into its declarations, so a version that only support files
          # declare may still be locked by this project, for example as a transitive dependency. Keep that copy, with
          # the lockfile's metadata (development-only, bundled), which the merge with a declaration drops.
          locked_copy = locked_copies.find { |copy| copy.version == version.version }
          return unless locked_copy

          subdependency_metadata = locked_copy.subdependency_metadata
        end

        Dependency.new(
          name: version.name,
          version: version.version,
          requirements: own_requirements,
          package_manager: version.package_manager,
          previous_version: version.previous_version,
          previous_requirements: version.previous_requirements,
          directory: version.directory,
          subdependency_metadata: subdependency_metadata,
          removed: version.removed?,
          metadata: version.metadata
        )
      end

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      def support_package_files
        @support_package_files ||= T.let(sub_package_files.select(&:support_file?), T.nilable(T::Array[DependencyFile]))
      end

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      def sub_package_files
        return T.must(@sub_package_files) if defined?(@sub_package_files)

        files = dependency_files.select { |f| f.name.end_with?(MANIFEST_FILENAME) }
                                .reject { |f| f.name == MANIFEST_FILENAME }
                                .reject { |f| f.name.include?("node_modules/") }
        @sub_package_files ||= T.let(files, T.nilable(T::Array[Dependabot::DependencyFile]))
      end

      sig { returns(T::Array[DependencyFile]) }
      def package_files
        @package_files ||= T.let(
          [
            dependency_files.find { |f| f.name == MANIFEST_FILENAME },
            *sub_package_files
          ].compact,
          T.nilable(T::Array[DependencyFile])
        )
      end

      sig { returns(T.class_of(Dependabot::NpmAndYarn::Version)) }
      def version_class
        NpmAndYarn::Version
      end

      sig { returns(T.class_of(Dependabot::NpmAndYarn::Requirement)) }
      def requirement_class
        NpmAndYarn::Requirement
      end
    end
  end
end

Dependabot::FileParsers
  .register(Dependabot::NpmAndYarn::ECOSYSTEM, Dependabot::NpmAndYarn::FileParser)
