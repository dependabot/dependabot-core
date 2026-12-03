# typed: strict
# frozen_string_literal: true

require "toml-rb"
require "open3"
require "uri"
require "dependabot/dependency"
require "dependabot/errors"
require "dependabot/shared_helpers"
require "dependabot/uv/language_version_manager"
require "dependabot/uv/lockfile_document"
require "dependabot/uv/version"
require "dependabot/uv/requirement"
require "dependabot/uv/file_parser/python_requirement_parser"
require "dependabot/uv/file_updater"
require "dependabot/uv/native_helpers"
require "dependabot/uv/name_normaliser"
require "dependabot/uv/requirement_suffix_helper"
require "dependabot/uv/sources_table"

module Dependabot
  module Uv
    class FileUpdater
      # rubocop:disable-next Metrics/ClassLength
      class LockFileUpdater
        extend T::Sig

        require_relative "pyproject_preparer"
        require_relative "version_config_parser"
        require_relative "lock_file_error_handler"
        require_relative "lock_index_credential_matcher"

        REQUIRED_FILES = %w(pyproject.toml uv.lock).freeze # At least one of these files should be present

        sig { returns(T::Array[Dependency]) }
        attr_reader :dependencies

        sig { returns(T::Array[DependencyFile]) }
        attr_reader :dependency_files

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig { returns(T.nilable(T::Array[T.nilable(String)])) }
        attr_reader :index_urls

        sig { returns(T.nilable(String)) }
        attr_reader :repo_contents_path

        sig { returns(T.nilable(String)) }
        attr_reader :target_requirement

        sig do
          params(
            dependencies: T::Array[Dependency],
            dependency_files: T::Array[DependencyFile],
            credentials: T::Array[Dependabot::Credential],
            index_urls: T.nilable(T::Array[T.nilable(String)]),
            repo_contents_path: T.nilable(String),
            target_requirement: T.nilable(String)
          ).void
        end
        def initialize(
          dependencies:,
          dependency_files:,
          credentials:,
          index_urls: nil,
          repo_contents_path: nil,
          target_requirement: nil
        )
          @dependencies = dependencies
          @dependency_files = dependency_files
          @credentials = credentials
          @index_urls = index_urls
          @repo_contents_path = repo_contents_path
          @target_requirement = target_requirement
          @prepared_pyproject = T.let(nil, T.nilable(String))
          @updated_lockfile_content = T.let(nil, T.nilable(String))
          @pyproject = T.let(nil, T.nilable(Dependabot::DependencyFile))
          @target_version_fallback = T.let(false, T::Boolean)
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def updated_dependency_files
          @updated_dependency_files ||= T.let(
            fetch_updated_dependency_files,
            T.nilable(T::Array[Dependabot::DependencyFile])
          )
        end

        private

        sig { returns(T.nilable(Dependabot::Dependency)) }
        def dependency
          # For now, we'll only ever be updating a single dependency
          T.must(dependencies.first)
        end

        sig { returns(T::Boolean) }
        def build_system_only_dependency?
          return false unless dependency

          groups = T.must(dependency).requirements.flat_map { |req| req.groups || [] }.compact.uniq
          return false if groups.empty?

          groups.all?("build-system")
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def fetch_updated_dependency_files
          return [] unless create_or_update_lock_file?

          updated_files = pyproject_files.filter_map do |file|
            next unless file_changed?(file)

            updated = updated_file(
              file: file,
              content: T.must(updated_pyproject_content_for(file))
            )
            # support_file must be false to prevent DependencyChangeBuilder from discarding the inner TOML,
            # since doing so causes a conflict between the updated lock file and the committed TOML
            # and breaks `uv sync --locked` in CI.
            updated.support_file = false
            updated
          end

          if lockfile && !build_system_only_dependency?
            # Use updated_lockfile_content which might raise if the lockfile doesn't change
            new_content = updated_lockfile_content

            if T.must(lockfile).content == new_content
              raise DependencyFileContentNotChanged, "Expected lockfile to change!"
            end

            updated_files << updated_file(file: T.must(lockfile), content: new_content)
          end

          updated_files
        end

        sig { returns(T.nilable(String)) }
        def updated_pyproject_content
          updated_pyproject_content_for(T.must(pyproject))
        end

        sig { params(file: Dependabot::DependencyFile).returns(T.nilable(String)) }
        def updated_pyproject_content_for(file)
          content = T.must(file.content)
          return content unless file_changed?(file)

          updated_content = content.dup
          nothing_to_rewrite = T.let(false, T::Boolean)

          T.must(dependency).requirements.zip(T.must(T.must(dependency).previous_requirements)).each do |new_r, old_r|
            next unless new_r.file == file.name && T.must(old_r).file == file.name

            rewritten = rewrite_requirement(updated_content, new_r, T.must(old_r))
            nothing_to_rewrite = true if rewritten.nil?
            updated_content = rewritten if rewritten
          end

          return content if nothing_to_rewrite && content == updated_content

          raise DependencyFileContentNotChanged, "Content did not change!" if content == updated_content

          updated_content
        end

        sig do
          params(
            dep: Dependabot::Dependency,
            content: String,
            new_r: Dependabot::DependencyRequirement,
            old_r: Dependabot::DependencyRequirement
          ).returns(String)
        end
        def replace_dep(dep, content, new_r, old_r)
          new_req = new_r.requirement_string
          old_req = old_r.requirement_string
          escaped_name = escape_package_name(dep.name)

          regex = /(["']#{escaped_name})([^"']+)(["'])/x

          replaced = T.let(false, T::Boolean)

          updated_content = content.gsub(regex) do
            captured_requirement = Regexp.last_match(2)

            requirement_body, suffix = RequirementSuffixHelper.split(T.must(captured_requirement))

            next Regexp.last_match(0) unless old_req

            if requirements_match?(T.must(requirement_body), old_req)
              replaced = true
              "#{Regexp.last_match(1)}#{new_req}#{suffix}#{Regexp.last_match(3)}"
            else
              Regexp.last_match(0)
            end
          end
          unless replaced
            updated_content = content.sub(regex) do
              captured_requirement = Regexp.last_match(2)
              _, suffix = RequirementSuffixHelper.split(T.must(captured_requirement))

              "#{Regexp.last_match(1)}#{new_req}#{suffix}#{Regexp.last_match(3)}"
            end
          end

          updated_content
        end

        sig { returns(T::Boolean) }
        def git_dependency?
          T.must(dependency).requirements.any? { |r| r.source_string("type") == "git" }
        end

        # nil when this file has nothing to rewrite: updated_git_requirements stamps the resolved source
        # onto every requirement of the merged dependency, including one from a manifest that does not
        # declare it, and that file had nothing to rewrite before this either.
        sig do
          params(
            content: String,
            new_r: Dependabot::DependencyRequirement,
            old_r: Dependabot::DependencyRequirement
          ).returns(T.nilable(String))
        end
        def rewrite_requirement(content, new_r, old_r)
          return replace_git_tag(T.must(dependency), content, new_r, old_r) if git_tag_moved?(new_r, old_r)
          return nil if git_source_arrived?(new_r, old_r)

          replace_dep(T.must(dependency), content, new_r, old_r)
        end

        sig do
          params(new_r: Dependabot::DependencyRequirement, old_r: Dependabot::DependencyRequirement)
            .returns(T::Boolean)
        end
        def git_source_arrived?(new_r, old_r)
          new_r.source_string("type") == "git" && old_r.source_string("type").nil?
        end

        sig do
          params(new_r: Dependabot::DependencyRequirement, old_r: Dependabot::DependencyRequirement)
            .returns(T::Boolean)
        end
        def git_tag_moved?(new_r, old_r)
          return false unless new_r.source_string("type") == "git"
          return false unless old_r.source_string("type") == "git"

          old_ref = old_r.source_string("ref")
          new_ref = new_r.source_string("ref")
          return false if old_ref.nil? || new_ref.nil?

          old_ref != new_ref
        end

        sig do
          params(
            dep: Dependabot::Dependency,
            content: String,
            new_r: Dependabot::DependencyRequirement,
            old_r: Dependabot::DependencyRequirement
          ).returns(String)
        end
        def replace_git_tag(dep, content, new_r, old_r)
          old_ref = T.must(old_r.source_string("ref"))
          new_ref = T.must(new_r.source_string("ref"))

          key = raw_source_key(content, dep.name, old_ref)
          return content unless key

          span = SourcesTable.span(content)
          return content unless span

          rewritten = span[1].sub(SourcesTable.tag_regex(key, old_ref)) do
            "#{Regexp.last_match(1)}#{new_ref}#{Regexp.last_match(2)}"
          end
          candidate = content.dup.tap { |c| c[span[0]] = rewritten }
          moved_tag?(candidate, key, new_ref) ? candidate : content
        end

        # The table is located by pattern over raw text, so a [tool.uv.sources] block quoted inside
        # a string can answer for the real one. Asking TOML what the result says the tag is turns any
        # such surprise into the no-op this had before, instead of an edit reported as a bump.
        sig { params(content: String, key: String, ref: String).returns(T::Boolean) }
        def moved_tag?(content, key, ref)
          TomlRB.parse(content).dig("tool", "uv", "sources", key, "tag") == ref
        rescue TomlRB::ParseError
          false
        end

        # uv resolves a source under PEP 508 normalisation, so the file's key can differ from dep.name.
        # Two keys can normalise the same - `pkg` and `Pkg_` - so the ref decides between them: the
        # one whose entry actually carries it is the one the parser attached, and the only one this
        # can rewrite.
        sig { params(content: String, name: String, ref: String).returns(T.nilable(String)) }
        def raw_source_key(content, name, ref)
          sources = TomlRB.parse(content).dig("tool", "uv", "sources")
          return nil unless sources.is_a?(Hash)

          table = SourcesTable.span(content)&.last
          return nil unless table

          normalised = normalise(name)
          sources.keys.find do |key|
            normalise(key) == normalised && table.match?(SourcesTable.tag_regex(key, ref))
          end
        rescue TomlRB::ParseError
          nil
        end

        sig { params(req1: String, req2: String).returns(T::Boolean) }
        def requirements_match?(req1, req2)
          normalized_requirement(req1) == normalized_requirement(req2)
        end

        sig { params(req: String).returns(String) }
        def normalized_requirement(req)
          req.split(",").map(&:strip).sort.join(",")
        end

        sig { returns(String) }
        def updated_lockfile_content
          @updated_lockfile_content ||=
            begin
              original_content = T.must(lockfile).content
              # Extract the original requires-python value to preserve it
              original_requires_python = T.must(original_content)
                                          .match(/requires-python\s*=\s*["']([^"']+)["']/)&.captures&.first

              # Store the original Python version requirement for later use
              @original_python_version = T.let(original_requires_python, T.nilable(String))

              new_lockfile = updated_lockfile_content_for(prepared_pyproject)

              # Normalize line endings to ensure proper comparison
              new_lockfile = normalize_line_endings(new_lockfile, T.must(original_content))

              result = new_lockfile

              # Restore the original requires-python if it exists
              if original_requires_python
                result = result.gsub(
                  /requires-python\s*=\s*["'][^"']+["']/,
                  "requires-python = \"#{original_requires_python}\""
                )
              end

              result
            end
        end

        # Helper method to normalize line endings between two strings
        sig { params(content: String, reference: String).returns(String) }
        def normalize_line_endings(content, reference)
          # Check if reference has escaped newlines like "\n" +
          if reference.include?("\\n")
            content.gsub("\n", "\\n")
          else
            content
          end
        end

        sig { returns(String) }
        def prepared_pyproject
          @prepared_pyproject ||=
            begin
              content = updated_pyproject_content
              content = sanitize(T.must(content))
              content
            end
        end

        sig { params(pyproject_content: String).returns(String) }
        def sanitize(pyproject_content)
          PyprojectPreparer
            .new(pyproject_content: pyproject_content)
            .sanitize
        end

        sig { params(pyproject_content: String).returns(String) }
        def updated_lockfile_content_for(pyproject_content)
          SharedHelpers.in_a_temporary_repo_directory(directory, repo_contents_path) do
            SharedHelpers.with_git_configured(credentials: credentials) do
              write_temporary_dependency_files(pyproject_content)

              # Set up Python environment using LanguageVersionManager
              setup_python_environment

              run_update_command

              lockfile_content = File.read("uv.lock")
              validate_target_version(lockfile_content) if @target_version_fallback
              lockfile_content
            end
          end
        rescue SharedHelpers::HelperSubprocessFailed => e
          error_handler.handle_uv_error(e)
        end

        sig { returns(LockFileErrorHandler) }
        def error_handler
          @error_handler ||= T.let(LockFileErrorHandler.new, T.nilable(LockFileErrorHandler))
        end

        sig { returns(T.nilable(String)) }
        def run_update_command
          options = lock_options
          options_fingerprint = lock_options_fingerprint(options)

          # Use pyenv exec to ensure we're using the correct Python environment
          # Include the target version to respect ignore conditions and avoid upgrading
          # to the absolute latest version (which may be blocked by ignore rules)
          dep_name = T.must(dependency).name
          dep_version = T.must(dependency).version
          # Strip extras from the package name for the uv lock command
          # uv lock --upgrade-package expects the base package name without extras
          base_dep_name = normalise(dep_name)
          package_spec =
            if git_dependency?
              # There is no index to pin a version against: the ref in [tool.uv.sources] has already
              # been rewritten, so re-resolving the package by name is what picks the new tag up.
              base_dep_name
            elsif target_requirement
              "#{base_dep_name}#{target_requirement}"
            elsif dep_version
              "#{base_dep_name}==#{dep_version}"
            else
              base_dep_name
            end

          command = "pyenv exec uv lock --upgrade-package #{package_spec} #{options}"
          fingerprint = "pyenv exec uv lock --upgrade-package <dependency_name> #{options_fingerprint}"

          env_vars = pyproject_index_env_vars.merge(setuptools_scm_pretend_version_env_vars)

          begin
            run_command(command, fingerprint: fingerprint, env: env_vars)
          rescue SharedHelpers::HelperSubprocessFailed => e
            raise unless dep_version && !git_dependency? && !target_requirement && resolution_error?(e)

            # uv lock files are universal: a target can be resolvable for one Python or platform
            # split while another split must keep an older compatible version. An exact pin applies
            # the target to every split, so retry with it as an upper bound instead. The upper bound
            # still prevents uv from ignoring Dependabot's ignore rules.
            Dependabot.logger.info(
              "Failed to upgrade to #{dep_name}==#{dep_version}, retrying with it as an upper bound"
            )
            @target_version_fallback = true
            fallback_command = "pyenv exec uv lock --upgrade-package #{base_dep_name}<=#{dep_version} #{options}"
            run_command(fallback_command, fingerprint: fingerprint, env: env_vars)
          end
        end

        sig { params(error: SharedHelpers::HelperSubprocessFailed).returns(T::Boolean) }
        def resolution_error?(error)
          error.message.include?("No solution found when resolving dependencies") ||
            error.message.include?(LockFileErrorHandler::RESOLUTION_IMPOSSIBLE_ERROR)
        end

        sig { params(lockfile_content: String).void }
        def validate_target_version(lockfile_content)
          dep_version = T.must(dependency).version
          return unless dep_version && Uv::Version.correct?(dep_version)

          target_version = Uv::Version.new(dep_version)
          dependency_name = normalise(T.must(dependency).name)
          lockfile = Dependabot::DependencyFile.new(name: "uv.lock", content: lockfile_content)
          target_locked = LockfileDocument.from_file(lockfile).resolution_packages.any? do |package|
            normalise(package.name) == dependency_name &&
              Uv::Version.correct?(package.version) &&
              Uv::Version.new(package.version) == target_version
          end
          return if target_locked

          raise Dependabot::UpdateNotPossible, [T.must(dependency).name]
        end

        sig { params(command: String, fingerprint: T.nilable(String), env: T::Hash[String, String]).returns(String) }
        def run_command(command, fingerprint: nil, env: {})
          Dependabot.logger.info("Running command: #{command}")
          SharedHelpers.run_shell_command(command, fingerprint: fingerprint, env: env)
        end

        sig { params(pyproject_content: String).void }
        def write_temporary_dependency_files(pyproject_content)
          dependency_files.each do |file|
            path = file.name
            FileUtils.mkdir_p(Pathname.new(path).dirname)
            content = if file.name == "pyproject.toml"
                        pyproject_content
                      elsif file.name.end_with?("pyproject.toml") && file_changed?(file)
                        T.must(updated_pyproject_content_for(file))
                      else
                        T.must(file.content)
                      end

            File.write(path, content)
          end

          ensure_version_file_directories
        end

        sig { void }
        def ensure_version_file_directories
          all_version_configs.each do |config|
            config.write_paths.each do |write_path|
              dir = Pathname.new(write_path).dirname
              next if dir.to_s == "." || dir.to_s.empty?

              Dependabot.logger.info("Creating directory for version file: #{dir}")
              FileUtils.mkdir_p(dir)
            end
          end
        end

        sig { void }
        def setup_python_environment
          Dependabot.logger.info("Setting up Python environment using LanguageVersionManager")

          begin
            language_version_manager.install_required_python

            python_version = language_version_manager.python_version
            Dependabot.logger.info("Setting Python version to #{python_version}")
            SharedHelpers.run_shell_command("pyenv local #{python_version}")

            Dependabot.logger.info("Using pre-installed uv package")
          rescue StandardError => e
            Dependabot.logger.warn("Error setting up Python environment: #{e.message}")
            Dependabot.logger.info("Falling back to system Python")
          end
        end

        sig { params(url: String).returns(String) }
        def sanitize_env_name(url)
          url.gsub(%r{^https?://}, "").gsub(/[^a-zA-Z0-9]/, "_").upcase
        end

        sig { returns(String) }
        def lock_options
          options = lock_index_options

          options.join(" ")
        end

        sig { returns(T::Array[String]) }
        def lock_index_options
          filtered_credentials = filtered_python_index_credentials
          options = T.let([], T::Array[String])
          used_credential_urls = T.let([], T::Array[String])
          default_index_used = T.let(false, T::Boolean)

          default_index_used = add_lockfile_registry_options(
            filtered_credentials: filtered_credentials,
            options: options,
            used_credential_urls: used_credential_urls,
            default_index_used: default_index_used
          )

          add_fallback_index_options(
            filtered_credentials: filtered_credentials,
            options: options,
            used_credential_urls: used_credential_urls,
            default_index_used: default_index_used
          )

          options.uniq
        end

        sig { returns(T::Array[Dependabot::Credential]) }
        def filtered_python_index_credentials
          credentials
            .select { |cred| cred["type"] == "python_index" }
            .reject { |cred| skip_lock_index_credential?(cred) }
        end

        # Skip credentials whose index is already declared in pyproject.toml; those are
        # authenticated via UV_INDEX_<NAME>_* env vars (see #pyproject_index_env_vars) so uv
        # uses the pyproject.toml index entry directly, avoiding a duplicate --index flag.
        sig { params(credential: Dependabot::Credential).returns(T::Boolean) }
        def skip_lock_index_credential?(credential)
          defined_in_pyproject?(credential)
        end

        sig do
          params(
            filtered_credentials: T::Array[Dependabot::Credential],
            options: T::Array[String],
            used_credential_urls: T::Array[String],
            default_index_used: T::Boolean
          ).returns(T::Boolean)
        end
        def add_lockfile_registry_options(filtered_credentials:, options:, used_credential_urls:, default_index_used:)
          credential_matcher = LockIndexCredentialMatcher.new(credentials: filtered_credentials)

          uv_lock_registry_urls.each do |registry_url|
            credential = credential_matcher.best_credential_for_registry_url(registry_url)
            next unless credential

            used_credential_urls << credential["index-url"].to_s
            default_index_used = add_lock_index_option(
              credential: credential,
              url: authed_registry_url(credential, registry_url),
              options: options,
              default_index_used: default_index_used
            )
          end

          default_index_used
        end

        sig do
          params(
            filtered_credentials: T::Array[Dependabot::Credential],
            options: T::Array[String],
            used_credential_urls: T::Array[String],
            default_index_used: T::Boolean
          ).returns(T::Boolean)
        end
        def add_fallback_index_options(filtered_credentials:, options:, used_credential_urls:, default_index_used:)
          # Fall back to credential URLs for indices not represented in uv.lock.
          filtered_credentials.each do |credential|
            next if used_credential_urls.include?(credential["index-url"].to_s)

            default_index_used = add_lock_index_option(
              credential: credential,
              url: AuthedUrlBuilder.authed_url(credential: credential),
              options: options,
              default_index_used: default_index_used
            )
          end

          default_index_used
        end

        sig do
          params(
            credential: Dependabot::Credential,
            url: String,
            options: T::Array[String],
            default_index_used: T::Boolean
          ).returns(T::Boolean)
        end
        def add_lock_index_option(credential:, url:, options:, default_index_used:)
          options << option_for_credential_url(credential, url, default_index_used: default_index_used)
          default_index_used || credential.replaces_base?
        end

        sig do
          params(credential: Dependabot::Credential, url: String, default_index_used: T::Boolean).returns(String)
        end
        def option_for_credential_url(credential, url, default_index_used:)
          if credential.replaces_base? && !default_index_used
            "--default-index #{url}"
          else
            "--index #{url}"
          end
        end

        sig { params(credential: Dependabot::Credential, registry_url: String).returns(String) }
        def authed_registry_url(credential, registry_url)
          lock_credential = Dependabot::Credential.new(credential.to_h.merge("index-url" => registry_url))
          AuthedUrlBuilder.authed_url(credential: lock_credential)
        end

        sig { returns(T::Array[String]) }
        def uv_lock_registry_urls
          return [] unless lockfile&.content

          parsed = TomlRB.parse(T.must(lockfile).content)
          packages = parsed["package"]
          return [] unless packages.is_a?(Array)

          packages.filter_map do |package|
            source = package["source"]
            next unless source.is_a?(Hash)

            registry = source["registry"]
            registry if registry.is_a?(String)
          end.uniq
        rescue TomlRB::ParseError
          []
        end

        # Checks if a credential's index URL matches any index defined in pyproject.toml.
        # When true, authentication is provided via env vars so uv uses the pyproject.toml URL,
        # preserving URL format alignment between pyproject.toml and uv.lock.
        sig { params(credential: Dependabot::Credential).returns(T::Boolean) }
        def defined_in_pyproject?(credential)
          !find_index_name_for_credential(credential).nil?
        end

        # Strips trailing slashes and any embedded userinfo so a pyproject.toml URL like
        # https://oauth2accesstoken@host/path matches a credential URL like https://host/path.
        sig { params(url: String).returns(String) }
        def normalize_index_url(url)
          uri = URI.parse(url.chomp("/"))
          uri.user = nil
          uri.password = nil
          uri.to_s
        rescue URI::InvalidURIError
          url.chomp("/")
        end

        sig { returns(T::Hash[String, T::Hash[String, T.untyped]]) }
        def uv_indices
          @uv_indices ||= T.let(parse_uv_indices, T.nilable(T::Hash[String, T::Hash[String, T.untyped]]))
        end

        sig { returns(T::Hash[String, T::Hash[String, T.untyped]]) }
        def parse_uv_indices
          return {} unless pyproject&.content

          parsed = TomlRB.parse(T.must(pyproject).content)
          indices = parsed.dig("tool", "uv", "index")
          return {} unless indices.is_a?(Array)

          indices.each_with_object({}) do |index, result|
            name = index["name"]
            next unless name

            result[name] = {
              "url" => index["url"]
            }
          end
        rescue TomlRB::ParseError
          {}
        end

        # For hosted Dependabot, token will be nil since the credentials aren't present
        # (the proxy handles authentication). This is for those running Dependabot
        # themselves and for dry-run.
        sig { returns(T::Hash[String, String]) }
        def pyproject_index_env_vars
          python_index_creds = credentials.select { |cred| cred["type"] == "python_index" }
          python_index_creds.each_with_object(T.let({}, T::Hash[String, String])) do |cred, env_vars|
            env_vars.merge!(index_auth_env_vars_for(cred))
          end
        end

        sig { params(cred: Dependabot::Credential).returns(T::Hash[String, String]) }
        def index_auth_env_vars_for(cred)
          env_vars = T.let({}, T::Hash[String, String])
          index_name = find_index_name_for_credential(cred)

          unless index_name
            Dependabot.logger.debug(
              "python_index credential did not match a [[tool.uv.index]] entry; skipping UV_INDEX_* env vars"
            )
            return env_vars
          end

          env_name = index_name.upcase.gsub(/[^A-Z0-9]/, "_")
          username = cred["username"]
          password = cred["password"] || cred["token"]

          env_vars["UV_INDEX_#{env_name}_USERNAME"] = username if username
          env_vars["UV_INDEX_#{env_name}_PASSWORD"] = password if password

          return env_vars unless username || password

          Dependabot.logger.debug("Configured uv auth env vars for a matched [[tool.uv.index]] entry")
          env_vars
        end

        sig { params(credential: Dependabot::Credential).returns(T.nilable(String)) }
        def find_index_name_for_credential(credential)
          cred_url = normalize_index_url(credential["index-url"].to_s)

          uv_indices.each do |name, config|
            return name if normalize_index_url(config["url"].to_s) == cred_url
          end

          nil
        end

        sig { params(options: String).returns(String) }
        def lock_options_fingerprint(options)
          options.gsub(
            /--default-index\s+\S+/, "--default-index <default_index>"
          ).gsub(
            /--index\s+\S+/, "--index <index>"
          )
        end

        sig { params(name: T.any(String, Symbol)).returns(String) }
        def escape_package_name(name)
          name_str = name.to_s
          match = name_str.match(/\A([^\[]+)\[([^\]]+)\]\z/)

          # Handle extras: "pkg[extra1,extra2]" needs flexible matching for
          # whitespace around commas and any ordering of extras in source file
          if match
            base = Regexp.escape(T.must(match[1])).gsub(/\\[-_.]/, "[-_.]")
            extras = T.must(match[2]).split(",").map(&:strip)
            extras_patterns = extras.map { |e| Regexp.escape(e).gsub(/\\[-_.]/, "[-_.]") }
            # Use lookaheads so extras match in any order
            lookaheads = extras_patterns.map { |e| "(?=[^\\]]*#{e})" }.join
            "#{base}\\[#{lookaheads}[^\\]]+\\]"
          else
            # Per PEP 503, Python package names normalize -, _, and . to the same character
            Regexp.escape(name_str).gsub(/\\[-_.]/, "[-_.]")
          end
        end

        sig { params(file: T.nilable(DependencyFile)).returns(T::Boolean) }
        def file_changed?(file)
          return false unless file

          dependencies.any? do |dep|
            dep.requirements.any? { |r| r.file == file.name } &&
              requirement_changed?(file, dep)
          end
        end

        sig do
          params(file: T.nilable(DependencyFile), dependency: Dependency)
            .returns(T::Boolean)
        end
        def requirement_changed?(file, dependency)
          changed_requirements =
            dependency.requirements - T.must(dependency.previous_requirements)

          changed_requirements.any? { |f| f.file == T.must(file).name }
        end

        sig { params(file: Dependabot::DependencyFile, content: String).returns(Dependabot::DependencyFile) }
        def updated_file(file:, content:)
          updated_file = file.dup
          updated_file.content = content
          updated_file
        end

        sig { params(name: String).returns(String) }
        def normalise(name)
          NameNormaliser.normalise(name)
        end

        sig { returns(Dependabot::Uv::FileParser::PythonRequirementParser) }
        def python_requirement_parser
          @python_requirement_parser ||= T.let(
            FileParser::PythonRequirementParser.new(
              dependency_files: dependency_files
            ),
            T.nilable(FileParser::PythonRequirementParser)
          )
        end

        sig { returns(Dependabot::Uv::LanguageVersionManager) }
        def language_version_manager
          @language_version_manager ||= T.let(
            LanguageVersionManager.new(
              python_requirement_parser: python_requirement_parser
            ),
            T.nilable(LanguageVersionManager)
          )
        end

        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def pyproject
          @pyproject ||= T.let(
            dependency_files.find { |f| f.name == "pyproject.toml" },
            T.nilable(Dependabot::DependencyFile)
          )
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def pyproject_files
          dependency_files.select { |file| file.name.end_with?("pyproject.toml") }
        end

        sig { returns(String) }
        def directory
          dependency_files.first&.directory || "/"
        end

        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def lockfile
          @lockfile ||= T.let(uv_lock, T.nilable(Dependabot::DependencyFile))
        end

        sig { returns(String) }
        def python_helper_path
          NativeHelpers.python_helper_path
        end

        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def uv_lock
          dependency_files.find { |f| f.name == "uv.lock" }
        end

        sig { returns(T::Boolean) }
        def create_or_update_lock_file?
          return true if lockfile && T.must(dependency).requirements.empty?
          return true if T.must(dependency).requirements.any? { |req| req.file&.end_with?(*REQUIRED_FILES) }

          locked_with_unchanged_requirements?
        end

        # A requirements file that uv doesn't manage, such as requirements.txt, can list a package that uv.lock holds
        # as a dependency of a pyproject.toml dependency. uv lock updates it there. That file isn't rewritten, so this
        # applies only while its requirement stays the same (for example an unpinned name).
        sig { returns(T::Boolean) }
        def locked_with_unchanged_requirements?
          dep = T.must(dependency)
          return false unless lockfile
          return false unless dep.requirements == dep.previous_requirements

          locked_package_names.include?(normalise(dep.name))
        end

        sig { returns(T::Array[String]) }
        def locked_package_names
          packages = TomlRB.parse(T.must(lockfile).content)["package"]
          return [] unless packages.is_a?(Array)

          packages.filter_map { |package| normalise(package["name"]) if package.is_a?(Hash) && package["name"] }
        rescue TomlRB::ParseError
          []
        end

        sig { returns(T::Hash[String, String]) }
        def setuptools_scm_pretend_version_env_vars
          env_vars = T.let({}, T::Hash[String, String])

          all_version_configs.each do |config|
            package_name = config.package_name
            next if package_name.nil? || package_name.empty?
            next unless config.dynamic_version?

            package_env_name = package_name.upcase.gsub(/[-.]/, "_")
            version = config.fallback_version || "0.0.0"

            env_vars["SETUPTOOLS_SCM_PRETEND_VERSION_FOR_#{package_env_name}"] = version
          end

          env_vars
        end

        sig { returns(T::Array[VersionConfigParser::VersionConfig]) }
        def all_version_configs
          @all_version_configs ||= T.let(
            begin
              configs = []

              root_content = pyproject&.content
              if root_content
                parser = VersionConfigParser.new(
                  pyproject_content: root_content,
                  base_path: ".",
                  repo_root: "."
                )
                configs << parser.parse
              end

              dependency_files
                .select { |f| f.name.end_with?("pyproject.toml") && f.name != "pyproject.toml" }
                .each do |member_pyproject|
                  member_content = member_pyproject.content
                  next unless member_content

                  base_path = Pathname.new(member_pyproject.name).dirname.to_s
                  parser = VersionConfigParser.new(
                    pyproject_content: member_content,
                    base_path: base_path,
                    repo_root: "."
                  )
                  configs << parser.parse
                end

              configs
            end,
            T.nilable(T::Array[VersionConfigParser::VersionConfig])
          )
        end
      end
    end
  end
end
