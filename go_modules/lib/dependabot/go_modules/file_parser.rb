# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "open3"
require "dependabot/dependency"
require "dependabot/file_parsers/base/dependency_set"
require "dependabot/go_modules/go_work_parser"
require "dependabot/go_modules/go_mod_manifest"
require "dependabot/go_modules/path_converter"
require "dependabot/go_modules/replace_stubber"
require "dependabot/errors"
require "dependabot/file_parsers"
require "dependabot/file_parsers/base"
require "dependabot/go_modules/version"
require "dependabot/go_modules/language"
require "dependabot/go_modules/package_manager"

module Dependabot
  module GoModules
    class FileParser < Dependabot::FileParsers::Base
      extend T::Sig

      require_relative "file_parser/tool_lookup"

      # NOTE: repo_contents_path is typed as T.nilable(String) to maintain
      # compatibility with the base FileParser class signature. However,
      # we validate it's not nil at runtime since it's always required in production.
      sig do
        params(
          dependency_files: T::Array[Dependabot::DependencyFile],
          source: T.nilable(Dependabot::Source),
          repo_contents_path: T.nilable(String),
          credentials: T::Array[Dependabot::Credential],
          reject_external_code: T::Boolean,
          options: T::Hash[Symbol, T.untyped]
        ).void
      end
      def initialize(
        dependency_files:,
        source: nil,
        repo_contents_path: nil,
        credentials: [],
        reject_external_code: false,
        options: {}
      )
        super

        raise ArgumentError, "repo_contents_path is required" if repo_contents_path.nil?

        set_go_environment_variables
      end

      sig { override.returns(T::Array[Dependabot::Dependency]) }
      def parse
        dependency_set = Dependabot::FileParsers::Base::DependencySet.new
        manifests = parsed_manifests
        overrides = workspace_tool_overrides(manifests.values)
        offline_owners, resolved_owners = tool_owners(manifests.values, overrides)

        manifests.each do |file, parsed|
          resolved_modules = parsed.tool_paths.filter_map { |path| resolved_owners[path] }.to_set
          offline_modules = parsed.tool_paths.filter_map do |path|
            offline_owners[path] unless resolved_owners.key?(path)
          end.to_set
          parsed.requirements.each do |entry|
            next if skip_dependency_in_manifest?(entry, parsed)

            tool = resolved_modules.include?(entry.path) ||
                   (offline_modules.include?(entry.path) && !dependency_is_replaced_in?(entry, overrides))
            dependency_set << dependency_from_details(entry, file.name, tool)
          end
        end

        dependency_set.dependencies
      end

      sig { returns(Ecosystem) }
      def ecosystem
        @ecosystem ||= T.let(
          begin
            Ecosystem.new(
              name: ECOSYSTEM,
              package_manager: package_manager,
              language: language
            )
          end,
          T.nilable(Dependabot::Ecosystem)
        )
      end

      # Utility method to allow collaborators to check other go commands inside the parsed project's context
      sig { params(command: String).returns(String) }
      def run_in_parsed_context(command)
        SharedHelpers.in_a_temporary_repo_directory(T.must(source&.directory), repo_contents_path) do |path|
          # Create a fake empty module for local modules that are not inside the repository.
          # This allows us to run go commands that require all modules to be present.
          local_replacements.each do |_, stub_path|
            FileUtils.mkdir_p(stub_path)
            FileUtils.touch(File.join(stub_path, "go.mod"))
          end

          File.write("go.mod", go_mod_content)

          stdout, stderr, status = Open3.capture3(command)
          handle_parser_error(path, stderr) unless status.success?

          stdout
        end
      end

      private

      sig { void }
      def set_go_environment_variables
        set_goenv_variable
        set_goproxy_variable
        set_goprivate_variable
        set_gonoproxy_variable
        set_gonosumdb_variable
      end

      sig { void }
      def set_goenv_variable
        return unless go_env

        env_file = T.must(go_env)
        File.write(env_file.name, sanitize_go_env_content(T.must(env_file.content)))
        ENV["GOENV"] = Pathname.new(env_file.name).realpath.to_s
      end

      # Go's GOENV file format does not support shell-style quoting, but users
      # commonly write values like GOPROXY="https://..." which Go reads literally
      # (including the quotes), causing URL parse failures. Strip surrounding
      # matching " or ' from each value.
      sig { params(content: String).returns(String) }
      def sanitize_go_env_content(content)
        content.gsub(
          /
            ^          # start of line
            ([^=\n]+)  # key: one or more chars that are not = or newline
            =          # separator
            (["'])     # opening quote, captured for backreference
            (.*)       # value
            \2         # closing quote must match opening
            $          # end of line
          /x,
          '\1=\3'
        )
      end

      sig { void }
      def set_goprivate_variable
        return if go_env&.content&.include?("GOPRIVATE")
        return if go_env&.content&.include?("GOPROXY")
        return if goproxy_credentials.any?

        goprivate = T.cast(options.fetch(:goprivate, "*"), T.nilable(String))
        ENV["GOPRIVATE"] = goprivate if goprivate
      end

      # GONOPROXY explicitly controls which module paths skip the proxy.
      # Setting this overrides GOPRIVATE's default for proxy decisions, letting
      # us keep GOPRIVATE=* (to skip sumdb for unknown enterprise orgs) while
      # still routing public modules through proxy.golang.org. The literal
      # value "none" matches no module paths — see Go's mod_gonoproxy.txt test.
      sig { void }
      def set_gonoproxy_variable
        return if go_env_includes_any?(%w(GONOPROXY GOPRIVATE GOPROXY))
        return if goproxy_credentials.any?

        gonoproxy = T.cast(options.fetch(:gonoproxy, nil), T.nilable(String))
        ENV["GONOPROXY"] = gonoproxy if gonoproxy
      end

      # GONOSUMDB explicitly controls which module paths skip checksum DB
      # verification. Setting this overrides GOPRIVATE's default for sumdb,
      # letting us narrow the scope independently of proxy routing.
      sig { void }
      def set_gonosumdb_variable
        return if go_env_includes_any?(%w(GONOSUMDB GOPRIVATE))

        gonosumdb = T.cast(options.fetch(:gonosumdb, nil), T.nilable(String))
        ENV["GONOSUMDB"] = gonosumdb if gonosumdb
      end

      sig { params(keys: T::Array[String]).returns(T::Boolean) }
      def go_env_includes_any?(keys)
        content = go_env&.content
        return false unless content

        keys.any? { |key| content.index(key) }
      end

      sig { void }
      def set_goproxy_variable
        return if go_env&.content&.include?("GOPROXY")
        return if goproxy_credentials.empty?

        urls = goproxy_credentials.filter_map { |cred| cred["url"] }
        ENV["GOPROXY"] = "#{urls.join(',')},direct"
      end

      sig { returns(T::Array[Dependabot::Credential]) }
      def goproxy_credentials
        @goproxy_credentials ||= T.let(
          credentials.select do |cred|
            cred["type"] == "goproxy_server"
          end,
          T.nilable(T::Array[Dependabot::Credential])
        )
      end

      sig { returns(Ecosystem::VersionManager) }
      def package_manager
        @package_manager ||= T.let(
          PackageManager.new(T.must(go_toolchain_version)),
          T.nilable(Dependabot::GoModules::PackageManager)
        )
      end

      sig { returns(T.nilable(Ecosystem::VersionManager)) }
      def language
        @language ||= T.let(
          go_version ? Language.new(T.must(go_version)) : nil,
          T.nilable(Dependabot::GoModules::Language)
        )
      end

      sig { returns(T.nilable(String)) }
      def go_version
        @go_version ||= T.let(
          go_mod&.content&.match(/^go\s(\d+\.\d+(.\d+)*)/)&.captures&.first,
          T.nilable(String)
        )
      end

      sig { returns(T.nilable(String)) }
      def go_toolchain_version
        @go_toolchain_version ||= T.let(
          begin
            # Checks version based on the GOTOOLCHAIN in ENV
            version = SharedHelpers.run_shell_command("go version")
            version.match(/go\s*(\d+\.\d+(.\d+)*)/)&.captures&.first
          end,
          T.nilable(String)
        )
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def go_mod
        @go_mod ||= T.let(get_original_file("go.mod"), T.nilable(Dependabot::DependencyFile))
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def go_env
        @go_env ||= T.let(get_original_file("go.env"), T.nilable(Dependabot::DependencyFile))
      end

      sig { returns(T.nilable(Dependabot::DependencyFile)) }
      def go_work
        @go_work ||= T.let(get_original_file("go.work"), T.nilable(Dependabot::DependencyFile))
      end

      sig { returns(T::Boolean) }
      def workspace?
        !go_work.nil?
      end

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      def all_go_mods
        @all_go_mods ||= T.let(
          if go_work
            workspace_mod_names = GoWorkParser.use_paths(T.must(T.must(go_work).content)).map do |path|
              path == "." ? "go.mod" : "#{path}/go.mod"
            end
            dependency_files.select { |f| workspace_mod_names.include?(f.name) }
          else
            dependency_files.select { |f| f.name.end_with?("go.mod") }
          end,
          T.nilable(T::Array[Dependabot::DependencyFile])
        )
      end

      sig { returns(T::Hash[Dependabot::DependencyFile, GoModManifest]) }
      def parsed_manifests
        return { T.must(go_mod) => manifest } unless workspace?

        all_go_mods.to_h { |file| [file, read_manifest(file)] }
      end

      sig { params(file: Dependabot::DependencyFile).returns(GoModManifest) }
      def read_manifest(file)
        SharedHelpers.in_a_temporary_directory do |path|
          File.write(File.basename(file.name), file.content)

          command = file.name == "go.work" ? "go work edit -json" : "go mod edit -json"
          stdout, stderr, status = Open3.capture3(command)
          handle_parser_error(path, stderr, file_path: file.path) unless status.success?

          GoModManifest.from_json(stdout, file_path: file.path, command: command)
        end
      end

      sig { params(manifests: T::Array[GoModManifest]).returns(T::Array[GoModManifest::Replacement]) }
      def workspace_tool_overrides(manifests)
        work_file = go_work
        return [] unless work_file
        return [] if manifests.none? { |parsed| parsed.tool_paths.any? }

        read_manifest(work_file).replacements + manifests.flat_map(&:replacements)
      end

      sig do
        params(manifests: T::Array[GoModManifest], overrides: T::Array[GoModManifest::Replacement])
          .returns([T::Hash[String, String], T::Hash[String, T.nilable(String)]])
      end
      def tool_owners(manifests, overrides)
        tools = manifests.flat_map(&:tool_paths).uniq
        return [{}, {}] if tools.empty?

        main_modules = manifests.filter_map(&:module_path)
        roots = main_modules | manifests.flat_map { |parsed| parsed.requirements.map(&:path) }
        version_specific = overrides.filter_map { |replacement| replacement.old.path if replacement.old.version }
        offline, resolved = resolve_tool_modules(tools, roots, version_specific)
        eligible_tool_owners(offline, resolved, main_modules)
      end

      sig do
        params(
          offline: T::Hash[String, String],
          resolved: T::Hash[String, ToolLookup::Provider],
          main_modules: T::Array[String]
        ).returns([T::Hash[String, String], T::Hash[String, T.nilable(String)]])
      end
      def eligible_tool_owners(offline, resolved, main_modules)
        excluded = main_modules | resolved.values.filter_map { |provider| provider.path unless provider.eligible }
        [
          offline.reject { |_, owner| excluded.include?(owner) },
          resolved.transform_values { |provider| provider.path if provider.eligible }
        ]
      end

      sig do
        params(tools: T::Array[String], roots: T::Array[String], version_specific: T::Array[String])
          .returns([T::Hash[String, String], T::Hash[String, ToolLookup::Provider]])
      end
      def resolve_tool_modules(tools, roots, version_specific)
        owners = T.let({}, T::Hash[String, String])
        lookup = T.let([], T::Array[String])
        tools.each do |tool|
          candidates = roots.select { |root| tool == root || tool.start_with?("#{root}/") }
          owners[tool] = candidates.fetch(0) if candidates.one?
          lookup << tool if candidates.size > 1 || candidates.intersect?(version_specific)
        end
        [owners, lookup.empty? ? {} : lookup_tool_owners(lookup)]
      end

      sig { params(tools: T::Array[String]).returns(T::Hash[String, ToolLookup::Provider]) }
      def lookup_tool_owners(tools)
        ToolLookup.new(
          dependency_files: dependency_files,
          repo_contents_path: T.must(repo_contents_path),
          credentials: credentials,
          manifest: T.must(go_work || go_mod)
        ).resolve(tools)
      end

      sig { params(dep: GoModManifest::RequirementEntry, mod_manifest: GoModManifest).returns(T::Boolean) }
      def skip_dependency_in_manifest?(dep, mod_manifest)
        return true if dependency_is_replaced_in?(dep, mod_manifest.replacements)

        path_uri = URI.parse("https://#{dep.path}")
        !path_uri.host&.include?(".")
      rescue URI::InvalidURIError
        false
      end

      sig do
        params(details: GoModManifest::RequirementEntry, replacements: T::Array[GoModManifest::Replacement])
          .returns(T::Boolean)
      end
      def dependency_is_replaced_in?(details, replacements)
        replacements.any? do |replacement|
          replacement.old.path == details.path &&
            (replacement.old.version.nil? || replacement.old.version == details.version)
        end
      end

      sig { override.void }
      def check_required_files
        raise "No go.mod or go.work!" unless go_mod || go_work
      end

      sig { params(details: GoModManifest::RequirementEntry, file: String, tool: T::Boolean).returns(Dependabot::Dependency) }
      def dependency_from_details(details, file, tool)
        source = { type: "default", source: details.path }
        version = details.version&.sub(/^v?/, "")

        reqs = [{
          requirement: details.version,
          file: file,
          source: source,
          groups: []
        }]

        Dependency.new(
          name: details.path,
          version: version,
          requirements: details.indirect && !tool ? [] : reqs,
          package_manager: "go_modules"
        )
      end

      sig { returns(T::Hash[String, String]) }
      def local_replacements
        @local_replacements ||=
          # Find all the local replacements, and return them with a stub path
          # we can use in their place. Using generated paths is safer as it
          # means we don't need to worry about references to parent
          # directories, etc.
          T.let(
            ReplaceStubber.new(T.must(repo_contents_path)).stub_paths(manifest, go_mod&.directory),
            T.nilable(T::Hash[String, String])
          )
      end

      sig { returns(GoModManifest) }
      def manifest
        @manifest ||= T.let(read_manifest(T.must(go_mod)), T.nilable(GoModManifest))
      end

      sig { returns(T.nilable(String)) }
      def go_mod_content
        local_replacements.reduce(go_mod&.content) do |body, (path, stub_path)|
          body&.sub(path, stub_path)
        end
      end

      sig { params(path: T.any(Pathname, String), stderr: String, file_path: T.nilable(String)).returns(T.noreturn) }
      def handle_parser_error(path, stderr, file_path: nil)
        msg = stderr.gsub(path.to_s, "").strip
        resolved_path = file_path || go_mod&.path || go_work&.path || "go.mod"
        raise Dependabot::DependencyFileNotParseable.new(resolved_path, msg)
      end
    end
  end
end

Dependabot::FileParsers
  .register("go_modules", Dependabot::GoModules::FileParser)
