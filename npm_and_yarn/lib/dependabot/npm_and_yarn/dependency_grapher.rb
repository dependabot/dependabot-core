# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "uri"

require "dependabot/experiments"
require "dependabot/dependency_graphers"
require "dependabot/dependency_graphers/base"
require "dependabot/npm_and_yarn/file_parser"
require "dependabot/npm_and_yarn/package/registry_finder"
require "dependabot/npm_and_yarn/package_manager"
require "dependabot/npm_and_yarn/helpers"
require "dependabot/npm_and_yarn/version"

module Dependabot
  module NpmAndYarn
    class DependencyGrapher < Dependabot::DependencyGraphers::Base
      extend T::Sig

      require_relative "dependency_grapher/lockfile_generator"
      require_relative "dependency_grapher/npm_relationship_resolver"
      require_relative "dependency_grapher/yarn_relationship_resolver"
      require_relative "dependency_grapher/pnpm_relationship_resolver"

      sig { override.returns(Dependabot::DependencyFile) }
      def relevant_dependency_file
        # An ephemerally generated lockfile should not be reported as the
        # relevant file since it doesn't exist in the repository.
        return package_json if @ephemeral_lockfile_generated

        lockfile || package_json
      end

      # Override to expand multi-version dependencies into separate resolved
      # dependency entries. When the same package exists at multiple versions
      # (e.g., is-number@6.0.0 direct + is-number@7.0.0 transitive), each
      # version gets its own entry with correct subdependency edges.
      sig { override.returns(T::Hash[String, Dependabot::DependencyGraphers::ResolvedDependency]) }
      def resolved_dependencies
        prepare! unless prepared

        @dependencies.each_with_object({}) do |dep, resolved|
          all_versions = dep.metadata_dependencies(:all_versions) || [dep]

          all_versions.each do |version_dep|
            purl = build_purl(version_dep)
            next if resolved.key?(purl)

            resolved[purl] = Dependabot::DependencyGraphers::ResolvedDependency.new(
              package_url: purl,
              direct: version_dep.top_level? || !version_dep.metadata[:alias].nil?,
              runtime: version_dep.production?,
              dependencies: subdependency_purls_for(version_dep),
              metadata: metadata_for(version_dep)
            )
          end
        end
      end

      sig { override.void }
      def prepare!
        # Enable alias extraction for graph jobs so aliased packages appear
        # in the dependency graph for security scanning.
        file_parser.dealias_packages!

        # Use the lockfile's semver version for git dependencies so manifest and
        # lockfile entries deduplicate and match relationship resolver keys.
        parser = file_parser
        parser.prefer_lockfile_versions_for_git! if parser.is_a?(NpmAndYarn::FileParser)

        # Graph jobs never call `FileParser#parse` through `#ecosystem` (unlike
        # update/security jobs), so without this the npm engine constraint for
        # this directory would never be set up, and the thread-local npm
        # version selector would still hold whichever directory ran last (or
        # none at all). Force it here, before any npm command can run (namely
        # ephemeral lockfile generation below), so the right npm is active.
        file_parser.ecosystem

        if lockfile.nil?
          Dependabot.logger.info("No lockfile found, generating ephemeral lockfile for dependency graphing")
          generate_ephemeral_lockfile!
          emit_missing_lockfile_warning! if @ephemeral_lockfile_generated
        end
        super
      end

      private

      sig { returns(Dependabot::DependencyFile) }
      def package_json
        return T.must(@package_json) if defined?(@package_json)

        T.must(
          @package_json = T.let(
            T.must(dependency_files.find { |f| f.name.end_with?(NpmAndYarn::MANIFEST_FILENAME) }),
            T.nilable(Dependabot::DependencyFile)
          )
        )
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def lockfile
        return @lockfile if defined?(@lockfile)

        @lockfile = T.let(
          dependency_files.find do |f|
            f.name.end_with?(
              NpmPackageManager::LOCKFILE_NAME,
              YarnPackageManager::LOCKFILE_NAME,
              PNPMPackageManager::LOCKFILE_NAME
            )
          end,
          T.nilable(Dependabot::DependencyFile)
        )
      end

      sig { returns(T::Hash[String, T.untyped]) }
      def parsed_package_json
        @parsed_package_json ||= T.let(
          JSON.parse(T.must(package_json.content)),
          T.nilable(T::Hash[String, T.untyped])
        )
      rescue JSON::ParserError
        {}
      end

      sig { returns(T::Hash[Symbol, T.nilable(Dependabot::DependencyFile)]) }
      def lockfiles_hash
        @lockfiles_hash ||= T.let(
          {
            npm: dependency_files.find { |f| f.name.end_with?(NpmPackageManager::LOCKFILE_NAME) },
            yarn: dependency_files.find { |f| f.name.end_with?(YarnPackageManager::LOCKFILE_NAME) },
            pnpm: dependency_files.find { |f| f.name.end_with?(PNPMPackageManager::LOCKFILE_NAME) }
          },
          T.nilable(T::Hash[Symbol, T.nilable(Dependabot::DependencyFile)])
        )
      end

      sig { returns(String) }
      def detected_package_manager
        @detected_package_manager ||= T.let(
          PackageManagerDetector.new(
            lockfiles_hash,
            Dependabot::Package::NpmPackageManagerConfig.from_package_json(parsed_package_json)
          ).detect_package_manager,
          T.nilable(String)
        )
      end

      sig { void }
      def generate_ephemeral_lockfile!
        generator = LockfileGenerator.new(
          dependency_files: dependency_files,
          package_manager: detected_package_manager,
          credentials: file_parser.credentials
        )

        ephemeral_lockfile = generator.generate

        # Inject the ephemeral lockfile into the dependency files
        # so the file parser can use it
        inject_ephemeral_lockfile(ephemeral_lockfile)
        @ephemeral_lockfile_generated = T.let(true, T.nilable(T::Boolean))

        Dependabot.logger.info(
          "Successfully generated ephemeral #{ephemeral_lockfile.name} for dependency graphing"
        )
      rescue StandardError => e
        errored_fetching_subdependencies!
        @subdependency_error = e
        Dependabot.logger.warn(
          "Failed to generate ephemeral lockfile: #{e.message}. " \
          "Dependency versions may not be resolved."
        )
      end

      sig { params(ephemeral_lockfile: Dependabot::DependencyFile).void }
      def inject_ephemeral_lockfile(ephemeral_lockfile)
        dependency_files << ephemeral_lockfile

        # Clear our cached lockfile reference so it picks up the new one
        remove_instance_variable(:@lockfile) if instance_variable_defined?(:@lockfile)
        remove_instance_variable(:@lockfiles_hash) if instance_variable_defined?(:@lockfiles_hash)

        # Clear the FileParser's memoized lockfile references so it will
        # find the newly injected lockfile when parse is called
        file_parser.instance_variable_set(:@package_lock, nil)
        file_parser.instance_variable_set(:@yarn_lock, nil)
        file_parser.instance_variable_set(:@pnpm_lock, nil)
        # Also clear the lockfile_parser which parses lockfile content
        file_parser.instance_variable_set(:@lockfile_parser, nil)
        # Also clear the package_manager_helper which caches lockfile info
        file_parser.instance_variable_set(:@package_manager_helper, nil)
      end

      sig { void }
      def emit_missing_lockfile_warning!
        Dependabot.logger.warn(
          "No lockfile was found in this repository. " \
          "Dependabot generated a temporary lockfile to determine exact dependency versions.\n\n" \
          "To ensure consistent builds and security scanning, we recommend committing your " \
          "package-lock.json (npm), yarn.lock (yarn), or pnpm-lock.yaml (pnpm). " \
          "Without a committed lockfile, resolved dependency versions may change between scans " \
          "due to new package releases."
        )
      end

      sig { override.params(dependency: Dependabot::Dependency).returns(T::Array[String]) }
      def fetch_subdependencies(dependency)
        key = "#{dependency.name}@#{dependency.version}"
        package_relationships.fetch(key, [])
      end

      # Builds purl strings for subdependencies directly from the name@version
      # entries in package_relationships, without going through dependencies_by_name
      # which only holds one combined dep per package name.
      sig { params(dependency: Dependabot::Dependency).returns(T::Array[String]) }
      def subdependency_purls_for(dependency)
        return [] if errored_fetching_subdependencies

        key = "#{dependency.name}@#{dependency.version}"
        children = package_relationships.fetch(key, [])

        children.filter_map do |child_key|
          child_name, child_version = split_name_version(child_key)
          next unless child_name && child_version

          purl_name = child_name.sub(/^@/, "%40")
          format(PURL_TEMPLATE, type: "npm", name: purl_name, version: "@#{child_version}")
        end
      rescue StandardError => e
        errored_fetching_subdependencies!
        @subdependency_error = T.let(e, T.nilable(StandardError))
        Dependabot.logger.error("Error fetching subdependencies: #{e.message}")
        []
      end

      # Splits a "name@version" string, handling scoped packages like "@scope/pkg@1.0.0"
      sig { params(name_version: String).returns([T.nilable(String), T.nilable(String)]) }
      def split_name_version(name_version)
        # For scoped packages (@scope/name@version), find the second @
        at_index = if name_version.start_with?("@")
                     name_version.index("@", 1)
                   else
                     name_version.index("@")
                   end
        return [name_version, nil] unless at_index

        version = name_version[(at_index + 1)..]
        version = nil if version.nil? || version.empty?
        [name_version[0...at_index], version]
      end

      sig { returns(T::Hash[String, T::Array[String]]) }
      def package_relationships
        @package_relationships ||= T.let(
          fetch_package_relationships,
          T.nilable(T::Hash[String, T::Array[String]])
        )
      rescue StandardError => e
        errored_fetching_subdependencies!
        @subdependency_error = T.let(e, T.nilable(StandardError))
        Dependabot.logger.error("Error fetching subdependencies: #{e.message}")
        @package_relationships = {}
      end

      sig { returns(T::Hash[String, T::Array[String]]) }
      def fetch_package_relationships
        case detected_package_manager
        when NpmPackageManager::NAME
          NpmRelationshipResolver.new(T.must(lockfiles_hash[:npm])).relationships
        when YarnPackageManager::NAME
          YarnRelationshipResolver.new(T.must(lockfiles_hash[:yarn])).relationships
        when PNPMPackageManager::NAME
          PnpmRelationshipResolver.new(T.must(lockfiles_hash[:pnpm])).relationships
        else
          {}
        end
      end

      sig { params(dependency: Dependabot::Dependency).returns(T::Hash[String, String]) }
      def metadata_for(dependency)
        return {} unless Dependabot::Experiments.enabled?(:dependency_submission_source_url)

        raw_url = package_source_urls["#{dependency.name}@#{dependency.version}"] ||
                  fallback_source_url(dependency)
        url = sanitize_source_url(raw_url)
        url ? { "source_url" => url } : {}
      end

      sig { params(url: T.nilable(String)).returns(T.nilable(String)) }
      def sanitize_source_url(url)
        return nil unless url

        uri = URI.parse(url)
        uri.user = nil
        uri.password = nil
        uri.query = nil
        uri.fragment = nil
        uri.to_s
      rescue URI::InvalidURIError
        nil
      end

      sig { params(dependency: Dependabot::Dependency).returns(T.nilable(String)) }
      def fallback_source_url(dependency)
        return nil unless [YarnPackageManager::NAME, PNPMPackageManager::NAME].include?(detected_package_manager)

        version = dependency.version
        return nil unless version && Version.correct?(version)
        return nil if non_registry_dependency?(dependency)

        registry = registry_finder.registry_from_rc(dependency.name).delete_suffix("/")
        scopeless_name = dependency.name.split("/").last
        version_without_build_metadata = version.sub(/\+.*/, "")
        "#{registry}/#{dependency.name}/-/#{scopeless_name}-#{version_without_build_metadata}.tgz"
      rescue StandardError => e
        Dependabot.logger.warn("Error resolving fallback source URL for #{dependency.name}: #{e.message}")
        nil
      end

      sig { params(dependency: Dependabot::Dependency).returns(T::Boolean) }
      def non_registry_dependency?(dependency)
        dependency.requirements.any? do |req|
          req.source_string("type") == "git" ||
            req.requirement&.match?(/\A(?:file|link|workspace|portal|git|github|https?):/i)
        end
      end

      sig { returns(Package::RegistryFinder) }
      def registry_finder
        @registry_finder ||= T.let(
          Package::RegistryFinder.new(
            dependency: nil,
            credentials: file_parser.credentials,
            npmrc_file: dependency_files.find { |f| File.basename(f.name) == NpmPackageManager::RC_FILENAME },
            yarnrc_file: dependency_files.find { |f| File.basename(f.name) == YarnPackageManager::RC_FILENAME },
            yarnrc_yml_file: dependency_files.find { |f| File.basename(f.name) == YarnPackageManager::RC_YML_FILENAME }
          ),
          T.nilable(Package::RegistryFinder)
        )
      end

      sig { returns(T::Hash[String, String]) }
      def package_source_urls
        @package_source_urls ||= T.let(
          FileParser::LockfileParser.new(dependency_files: dependency_files).source_urls,
          T.nilable(T::Hash[String, String])
        )
      rescue StandardError => e
        Dependabot.logger.warn("Error resolving package source URLs: #{e.message}")
        @package_source_urls = {}
      end

      sig { override.params(_dependency: Dependabot::Dependency).returns(String) }
      def purl_pkg_for(_dependency)
        "npm"
      end

      # npm packages use the package name as-is for the purl
      sig { params(dependency: Dependabot::Dependency).returns(String) }
      def purl_name_for(dependency)
        # Handle scoped packages: @scope/name -> %40scope/name (URL encoded @)
        dependency.name.sub(/^@/, "%40")
      end
    end
  end
end

Dependabot::DependencyGraphers.register("npm_and_yarn", Dependabot::NpmAndYarn::DependencyGrapher)
