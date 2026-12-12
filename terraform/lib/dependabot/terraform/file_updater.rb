# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "fileutils"
require "json"

require "dependabot/file_updaters"
require "dependabot/file_updaters/base"
require "dependabot/dependency_requirement"
require "dependabot/errors"
require "dependabot/terraform/file_selector"
require "dependabot/terraform/requirement"
require "dependabot/shared_helpers"

module Dependabot
  module Terraform
    class FileUpdater < Dependabot::FileUpdaters::Base
      extend T::Sig

      require_relative "file_updater/provider_cli_config_builder"

      include FileSelector

      PRIVATE_MODULE_ERROR = /Could not download module.*code from\n.*\"(?<repo>\S+)\":/
      MODULE_NOT_INSTALLED_ERROR = /Module not installed.*module\s*\"(?<mod>\S+)\"/m
      GIT_HTTPS_PREFIX = %r{^git::https://}

      sig { override.returns(T::Array[Dependabot::DependencyFile]) }
      def updated_dependency_files
        updated_files = []

        [*terraform_files, *terragrunt_files].each do |file|
          next unless file_changed?(file)

          updated_content = updated_terraform_file_content(file)

          if updated_content == file.content
            raise no_files_changed_error("Content didn't change!", { unchanged_file: file.name })
          end

          updated_file = updated_file(file: file, content: updated_content)

          updated_files << updated_file unless updated_files.include?(updated_file)
        end
        updated_lockfile_content = update_lockfile_declaration(updated_files)

        if updated_lockfile_content && T.must(lockfile).content != updated_lockfile_content
          updated_files << updated_file(file: T.must(lockfile), content: updated_lockfile_content)
        end

        updated_files.compact!

        raise no_files_changed_error("No files changed!") if updated_files.none?

        updated_files
      ensure
        cleanup_terraform_cli_config
      end

      private

      # Terraform allows to use a module from the same source multiple times
      # To detect any changes in dependencies we need to overwrite an implementation from the base class
      #
      # Example (for simplicity other parameters are skipped):
      # previous_requirements = [{requirement: "0.9.1"}, {requirement: "0.11.0"}]
      # requirements = [{requirement: "0.11.0"}, {requirement: "0.11.0"}]
      #
      # Simple difference between arrays gives:
      # requirements - previous_requirements
      #  => []
      # which loses an information that one of our requirements has changed.
      #
      # By using symmetric difference:
      # (requirements - previous_requirements) | (previous_requirements - requirements)
      #  => [{requirement: "0.9.1"}]
      # we can detect that change.
      sig { params(file: Dependabot::DependencyFile, dependency: Dependabot::Dependency).returns(T::Boolean) }
      def requirement_changed?(file, dependency)
        changed_requirements =
          (dependency.requirements - T.must(dependency.previous_requirements)) |
          (T.must(dependency.previous_requirements) - dependency.requirements)

        changed_requirements.any? { |requirement| requirement.file == file.name }
      end

      sig { params(file: Dependabot::DependencyFile).returns(String) }
      def updated_terraform_file_content(file)
        content = T.must(file.content.dup)

        reqs = dependency.requirements.zip(T.must(dependency.previous_requirements))
                         .reject { |new_req, old_req| new_req == old_req }

        # Loop through each changed requirement and update the files and lockfile
        reqs.each do |new_req, old_req|
          raise "Bad req match" unless new_req.file == old_req&.file
          next unless new_req.file == file.name

          source_type = T.must(new_req.source_string("type"))
          case source_type
          when "git"
            update_git_declaration(new_req, old_req, content, file.name)
          when "registry", "provider"
            update_registry_declaration(new_req, old_req, content)
          else
            raise "Don't know how to update a #{source_type} declaration!"
          end
        end

        content
      end

      sig do
        params(
          new_req: Dependabot::DependencyRequirement,
          old_req: T.nilable(Dependabot::DependencyRequirement),
          updated_content: String,
          filename: String
        )
          .void
      end
      def update_git_declaration(new_req, old_req, updated_content, filename)
        url = T.must(old_req&.source_string("url")).gsub(%r{^https://}, "")
        old_ref = T.must(old_req&.source_string("ref"))
        new_ref = T.must(new_req.source_string("ref"))
        tag = old_ref
        url_regex = /#{Regexp.quote(url)}.*ref=#{Regexp.quote(tag)}/

        declaration_regex = git_declaration_regex(filename)

        updated_content.sub!(declaration_regex) do |regex_match|
          regex_match.sub(url_regex) do |url_match|
            url_match.sub(old_ref, new_ref)
          end
        end
      end

      sig do
        params(
          new_req: Dependabot::DependencyRequirement,
          old_req: T.nilable(Dependabot::DependencyRequirement),
          updated_content: String
        )
          .void
      end
      def update_registry_declaration(new_req, old_req, updated_content)
        regex = if new_req.source_string("type") == "provider"
                  provider_declaration_regex(updated_content)
                else
                  registry_declaration_regex
                end

        old_requirement = T.must(old_req&.requirement_string)
        new_requirement = T.must(new_req.requirement_string)

        # Define and break down the version regex for better clarity
        version_key_pattern = /^\s*version\s*=\s*/
        version_value_pattern = /["'].*#{Regexp.escape(old_requirement)}.*['"]/
        version_regex = /#{version_key_pattern}#{version_value_pattern}/

        updated_content.gsub!(regex) do |regex_match|
          regex_match.sub(version_regex) do |req_line_match|
            req_line_match.sub!(old_requirement, new_requirement)
          end
        end
      end

      sig { params(content: String, declaration_regex: Regexp).returns(T::Array[String]) }
      def extract_provider_h1_hashes(content, declaration_regex)
        content.match(declaration_regex).to_s
               .match(hashes_object_regex).to_s
               .split("\n").map { |hash| hash.match(hashes_string_regex).to_s }
               .select { |h| h.match?(/^h1:/) }
      end

      sig { params(content: String, declaration_regex: Regexp).returns(String) }
      def remove_provider_h1_hashes(content, declaration_regex)
        content.match(declaration_regex).to_s
               .sub(hashes_object_regex, "")
      end

      sig do
        params(
          new_req: Dependabot::DependencyRequirement
        )
          .returns([String, String, Regexp])
      end
      def lockfile_details(new_req)
        content = T.must(lockfile).content.dup
        registry_hostname = T.must(new_req.source_string("registry_hostname"))
        module_identifier = T.must(new_req.source_string("module_identifier"))
        provider_source = "#{registry_hostname}/#{module_identifier}"
        declaration_regex = lockfile_declaration_regex(provider_source)

        [T.must(content), provider_source, declaration_regex]
      end

      sig { returns(T.nilable(T::Array[Symbol])) }
      def lookup_hash_architecture # rubocop:disable Metrics/AbcSize, Metrics/MethodLength, Metrics/PerceivedComplexity
        new_req = T.must(dependency.requirements.first)

        # NOTE: Only providers are included in the lockfile, modules are not
        return unless new_req.source_string("type") == "provider"

        architectures = []
        content, provider_source, declaration_regex = lockfile_details(new_req)
        hashes = extract_provider_h1_hashes(content, declaration_regex)

        # These are ordered in assumed popularity
        possible_architectures = %w(
          linux_amd64
          darwin_amd64
          windows_amd64
          darwin_arm64
          linux_arm64
        )

        base_dir = T.must(dependency_files.first).directory
        lockfile_hash_removed = remove_provider_h1_hashes(content, declaration_regex)

        # This runs in the same directory as the actual lockfile update so
        # the platform must be determined before the updated manifest files
        # are written to disk
        SharedHelpers.in_a_temporary_repo_directory(base_dir, repo_contents_path) do
          possible_architectures.each do |arch|
            # Exit early if we have detected all of the architectures present
            break if architectures.count == hashes.count

            # Terraform will update the lockfile in place so we use a fresh lockfile for each lookup
            File.write(".terraform.lock.hcl", lockfile_hash_removed)

            SharedHelpers.run_shell_command(
              "terraform providers lock -platform=#{arch} #{provider_source} -no-color",
              fingerprint: "terraform providers lock -platform=<arch> <provider_source> -no-color",
              env: terraform_env
            )

            updated_lockfile = File.read(".terraform.lock.hcl")
            updated_hashes = extract_provider_h1_hashes(updated_lockfile, declaration_regex)
            next if updated_hashes.nil?

            # Check if the architecture is present in the original lockfile
            hashes.each do |hash|
              updated_hashes.select { |h| h.match?(/^h1:/) }.each do |updated_hash|
                architectures.append(arch.to_sym) if hash == updated_hash
              end
            end

            File.delete(".terraform.lock.hcl")
          end
        rescue SharedHelpers::HelperSubprocessFailed => e
          if @retrying_lock && e.message.match?(MODULE_NOT_INSTALLED_ERROR)
            mod = T.must(e.message.match(MODULE_NOT_INSTALLED_ERROR)).named_captures.fetch("mod")
            raise Dependabot::DependencyFileNotResolvable, "Attempt to install module #{mod} failed"
          end
          raise if @retrying_lock || !e.message.include?("terraform init")

          # NOTE: Modules need to be installed before terraform can update the lockfile
          @retrying_lock = true
          run_terraform_init
          retry
        end

        architectures.to_a
      end

      sig { returns(T::Array[Symbol]) }
      def architecture_type
        @architecture_type ||= T.let(
          if lookup_hash_architecture.nil? || lookup_hash_architecture&.empty?
            [:linux_amd64]
          else
            T.must(lookup_hash_architecture)
          end,
          T.nilable(T::Array[Symbol])
        )
      end

      sig { params(updated_manifest_files: T::Array[Dependabot::DependencyFile]).returns(T.nilable(String)) }
      def update_lockfile_declaration(updated_manifest_files) # rubocop:disable Metrics/AbcSize, Metrics/MethodLength, Metrics/PerceivedComplexity
        return if lockfile.nil?

        new_req = T.must(dependency.requirements.first)
        # NOTE: Only providers are included in the lockfile, modules are not
        return unless new_req.source_string("type") == "provider"

        content, provider_source, declaration_regex = lockfile_details(new_req)
        lockfile_dependency_removed = content.sub(declaration_regex, "")
        original_dependency = content.scan(declaration_regex).first

        checkout_root = File.expand_path(repo_contents_path) if repo_contents_path
        SharedHelpers.in_a_temporary_repo_directory(T.must(dependency_files.first).directory, repo_contents_path) do
          # Determine the provider using the original manifest files
          platforms = architecture_type.map { |arch| "-platform=#{arch}" }.join(" ")
          updated_dependency = LockfileVersionUpdater.update_for_selected_version(
            dependency: dependency,
            terraform_files: [*terraform_files, *override_terraform_files, *json_override_terraform_files],
            updated_manifest_files: updated_manifest_files,
            selected_version: T.must(dependency.version),
            lockfile_dependency_removed: lockfile_dependency_removed,
            lockfile_dependency_present: !original_dependency.nil?,
            platforms: platforms,
            provider_source: provider_source,
            declaration_regex: declaration_regex,
            terraform_env: terraform_env,
            checkout_root: checkout_root
          )

          # Terraform will occasionally update h1 hashes without updating the version of the dependency
          # Here we make sure the dependency's version actually changes in the lockfile
          if original_dependency &&
             T.cast(updated_dependency.scan(declaration_regex).first, String).scan(/^\s*version\s*=.*/) !=
             T.cast(original_dependency, String).scan(/^\s*version\s*=.*/)
            content.sub!(declaration_regex, updated_dependency)
          end
        rescue SharedHelpers::HelperSubprocessFailed => e
          error_handler = FileUpdaterErrorHandler.new
          error_handler.handle_helper_subprocess_failed_error(e)

          if @retrying_lock && e.message.match?(MODULE_NOT_INSTALLED_ERROR)
            mod = T.must(e.message.match(MODULE_NOT_INSTALLED_ERROR)).named_captures.fetch("mod")
            raise Dependabot::DependencyFileNotResolvable, "Attempt to install module #{mod} failed"
          end
          raise if @retrying_lock || !e.message.include?("terraform init")

          # NOTE: Modules need to be installed before terraform can update the lockfile
          @retrying_lock = T.let(true, T.nilable(T::Boolean))
          run_terraform_init
          retry
        end

        content
      end

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      def json_override_terraform_files
        dependency_files.select do |file|
          file.name.match?(/\A(?:.*_)?override\.tf\.json\z/)
        end
      end

      sig { void }
      def run_terraform_init
        SharedHelpers.with_git_configured(credentials: credentials) do
          # -backend=false option used to ignore any backend configuration, as these won't be accessible
          # -input=false option used to immediately fail if it needs user input
          # -no-color option used to prevent any color characters being printed in the output
          SharedHelpers.run_shell_command(
            "terraform init -backend=false -input=false -no-color",
            env: terraform_env
          )
        rescue SharedHelpers::HelperSubprocessFailed => e
          output = e.message

          if output.match?(PRIVATE_MODULE_ERROR)
            repo = T.must(output.match(PRIVATE_MODULE_ERROR)).named_captures.fetch("repo")
            if repo&.match?(GIT_HTTPS_PREFIX)
              repo = repo.sub(GIT_HTTPS_PREFIX, "")
              repo = repo.sub(/\.git$/, "")
            end
            raise PrivateSourceAuthenticationFailure, repo
          end

          raise Dependabot::DependencyFileNotResolvable, "Error running `terraform init`: #{output}"
        end
      end

      sig { returns(Dependabot::Dependency) }
      def dependency
        # Terraform updates will only ever be updating a single dependency
        T.must(dependencies.first)
      end

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      def files_with_requirement
        filenames = dependency.requirements.map(&:file)
        dependency_files.select { |file| filenames.include?(file.name) }
      end

      sig { override.void }
      def check_required_files
        return if [*terraform_files, *terragrunt_files].any?

        raise "No Terraform configuration file!"
      end

      sig { returns(Regexp) }
      def hashes_object_regex
        /hashes\s*=\s*[^\]]*\]/m
      end

      sig { returns(Regexp) }
      def hashes_string_regex
        /(?<=\").*(?=\")/
      end

      sig { params(updated_content: String).returns(Regexp) }
      def provider_declaration_regex(updated_content)
        name = Regexp.escape(dependency.name)
        registry_host = Regexp.escape(registry_host_for(dependency))
        regex_version_preceeds = %r{
          (((?<!required_)version\s=\s*["'].*["'])
          (\s*source\s*=\s*["'](#{registry_host}/)?#{name}["']|\s*#{name}\s*=\s*\{.*))
        }mxi
        regex_source_preceeds = %r{
          ((source\s*=\s*["'](#{registry_host}/)?#{name}["']|\s*#{name}\s*=\s*\{.*)
          (?:(?!^\}).)+)
        }mxi

        if updated_content.match(regex_version_preceeds)
          regex_version_preceeds
        else
          regex_source_preceeds
        end
      end

      sig { returns(Regexp) }
      def registry_declaration_regex
        %r{
          (?<=\{)
          (?:(?!^\}).)*
          source\s*=\s*["']
            (#{Regexp.escape(registry_host_for(dependency))}/)?
            #{Regexp.escape(dependency.name)}
            (//modules/\S+)?
            ["']
          (?:(?!^\}).)*
        }mxi
      end

      sig { params(filename: String).returns(Regexp) }
      def git_declaration_regex(filename)
        # For terragrunt dependencies there's not a lot we can base the
        # regex on. Just look for declarations within a `terraform` block
        return /terraform\s*\{(?:(?!^\}).)*/m if terragrunt_file?(filename)

        # For modules we can do better - filter for module blocks that use the
        # name of the module
        module_name = T.must(dependency.name.split("::").first)
        /
         module\s+["']#{Regexp.escape(module_name)}["']\s*\{
         (?:(?!^\}).)*
        /mx
      end

      sig { params(dependency: Dependabot::Dependency).returns(String) }
      def registry_host_for(dependency)
        dependency.requirements.first&.source_string("registry_hostname") || "registry.terraform.io"
      end

      sig { params(provider_source: String).returns(Regexp) }
      def lockfile_declaration_regex(provider_source)
        /
          (?:(?!^\}).)*
          provider\s*["']#{Regexp.escape(provider_source)}["']\s*\{
          (?:(?!^\}).)*}
        /mix
      end

      sig { returns(T::Hash[String, String]) }
      def terraform_env
        @terraform_env ||= T.let(
          provider_cli_config_builder.env,
          T.nilable(T::Hash[String, String])
        )
      end

      sig { void }
      def cleanup_terraform_cli_config
        provider_cli_config_builder.cleanup
      end

      sig { returns(ProviderCliConfigBuilder) }
      def provider_cli_config_builder
        @provider_cli_config_builder ||= T.let(
          ProviderCliConfigBuilder.new(
            dependency: dependency,
            terraform_files: terraform_files
          ),
          T.nilable(ProviderCliConfigBuilder)
        )
      end
    end

    class FileUpdater
      class LockfileVersionUpdater
        extend T::Sig

        sig do
          params(
            dependency: Dependabot::Dependency,
            terraform_files: T::Array[Dependabot::DependencyFile],
            updated_manifest_files: T::Array[Dependabot::DependencyFile],
            selected_version: String,
            lockfile_dependency_removed: String,
            lockfile_dependency_present: T::Boolean,
            platforms: String,
            provider_source: String,
            declaration_regex: Regexp,
            terraform_env: T::Hash[String, String],
            checkout_root: T.nilable(String)
          ).returns(String)
        end
        def self.update_for_selected_version(
          dependency:,
          terraform_files:,
          updated_manifest_files:,
          selected_version:,
          lockfile_dependency_removed:,
          lockfile_dependency_present:,
          platforms:,
          provider_source:,
          declaration_regex:,
          terraform_env:,
          checkout_root:
        )
          updated_manifest_files.each { |file| File.write(file.name, file.content) }
          updated_files_by_name = updated_manifest_files.to_h { |file| [file.name, file] }
          terraform_files = terraform_files.map do |file|
            updated_files_by_name.delete(file.name) || file
          end + updated_files_by_name.values
          config_builder = FileUpdater::ProviderCliConfigBuilder.new(
            dependency: dependency,
            terraform_files: terraform_files,
            checkout_root: checkout_root
          )
          provider_configuration = config_builder.target_provider_configuration
          update(
            selected_version: selected_version,
            lockfile_dependency_removed: lockfile_dependency_removed,
            lockfile_dependency_present: lockfile_dependency_present,
            provider_configuration: provider_configuration,
            platforms: platforms,
            provider_source: provider_source,
            declaration_regex: declaration_regex,
            terraform_env: terraform_env
          )
        end

        sig do
          params(
            selected_version: String,
            lockfile_dependency_removed: String,
            lockfile_dependency_present: T::Boolean,
            provider_configuration: T.nilable([String, T::Array[String]]),
            platforms: String,
            provider_source: String,
            declaration_regex: Regexp,
            terraform_env: T::Hash[String, String]
          ).returns(String)
        end
        def self.update(
          selected_version:,
          lockfile_dependency_removed:,
          lockfile_dependency_present:,
          provider_configuration:,
          platforms:,
          provider_source:,
          declaration_regex:,
          terraform_env:
        )
          override_file = "zz_dependabot_override.tf"
          if provider_configuration && lockfile_dependency_present &&
             !File.exist?(override_file) && !File.symlink?(override_file)
            File.write(".terraform.lock.hcl", lockfile_dependency_removed)
            local_name, root_constraints = provider_configuration
            root_constraint = root_constraints.join(", ")
            if selected_version_allowed?(root_constraint, selected_version)
              contents = override_file_contents(
                local_name: local_name,
                provider_source: provider_source,
                selected_version: selected_version,
                root_constraint: root_constraint
              )
              pinned_dependency = if contents
                                    lock_with_override(
                                      override_file: override_file,
                                      contents: contents,
                                      lockfile_dependency_removed: lockfile_dependency_removed,
                                      platforms: platforms,
                                      provider_source: provider_source,
                                      declaration_regex: declaration_regex,
                                      terraform_env: terraform_env
                                    )
                                  end
              return restore_constraints(pinned_dependency, selected_version, root_constraints) if pinned_dependency
            end
          end

          lock(lockfile_dependency_removed, platforms, provider_source, declaration_regex, terraform_env)
        end

        sig do
          params(
            override_file: String,
            contents: String,
            lockfile_dependency_removed: String,
            platforms: String,
            provider_source: String,
            declaration_regex: Regexp,
            terraform_env: T::Hash[String, String]
          ).returns(T.nilable(String))
        end
        def self.lock_with_override(
          override_file:,
          contents:,
          lockfile_dependency_removed:,
          platforms:,
          provider_source:,
          declaration_regex:,
          terraform_env:
        )
          File.write(override_file, contents)
          lock(lockfile_dependency_removed, platforms, provider_source, declaration_regex, terraform_env)
        rescue SharedHelpers::HelperSubprocessFailed => e
          # The selected version can conflict with constraints in a child module.
          sanitized_message = FileUpdaterErrorHandler.new.sanitize_message(e.message)
          raise unless sanitized_message.match?(FileUpdaterErrorHandler::CONSTRAINTS_ERROR)

          nil
        ensure
          FileUtils.rm_f(override_file)
        end

        sig do
          params(
            lockfile_dependency_removed: String,
            platforms: String,
            provider_source: String,
            declaration_regex: Regexp,
            terraform_env: T::Hash[String, String]
          ).returns(String)
        end
        def self.lock(lockfile_dependency_removed, platforms, provider_source, declaration_regex, terraform_env)
          File.write(".terraform.lock.hcl", lockfile_dependency_removed)
          SharedHelpers.run_shell_command(
            "terraform providers lock #{platforms} #{provider_source}",
            fingerprint: "terraform providers lock <platforms> <provider_source>",
            env: terraform_env
          )
          T.cast(File.read(".terraform.lock.hcl").scan(declaration_regex).first, String)
        end

        sig { params(constraint: String, selected_version: String).returns(T::Boolean) }
        def self.selected_version_allowed?(constraint, selected_version)
          return true if constraint.empty?

          T.cast(
            Terraform::Requirement.new(constraint).satisfied_by?(Terraform::Version.new(selected_version)),
            T::Boolean
          )
        rescue ArgumentError
          false
        end

        sig do
          params(local_name: String, provider_source: String, selected_version: String, root_constraint: String)
            .returns(T.nilable(String))
        end
        def self.override_file_contents(local_name:, provider_source:, selected_version:, root_constraint:)
          return unless local_name.match?(/\A[A-Za-z][A-Za-z0-9-]*\z/)

          constraint = [root_constraint, "= #{selected_version}"].reject(&:empty?).join(", ")
          <<~HCL
            terraform {
              required_providers {
                #{local_name} = {
                  source  = #{JSON.generate(provider_source)}
                  version = #{JSON.generate(constraint)}
                }
              }
            }
          HCL
        end

        sig { params(provider: String, selected_version: String, original_constraints: T::Array[String]).returns(String) }
        def self.restore_constraints(provider, selected_version, original_constraints)
          exact_version = Terraform::Version.new(selected_version)
          originally_exact = original_constraints.reject(&:empty?).any? do |constraint|
            constraint.split(",").any? { |part| Terraform::Requirement.parse(part.strip) == ["=", exact_version] }
          end
          return provider if originally_exact

          provider.sub(/^[ \t]*constraints[ \t]*=[ \t]*"([^"]*)"\n?/) do |line|
            constraints = T.must(Regexp.last_match(1)).split(",").map(&:strip)
            constraints.reject! do |constraint|
              Terraform::Requirement.parse(constraint) == ["=", exact_version]
            end
            if constraints.empty?
              ""
            else
              line.sub(/"[^"]*"/, JSON.generate(constraints.join(", ")))
            end
          end
        end
      end
    end

    class FileUpdaterErrorHandler
      extend T::Sig

      RESOLVE_ERROR = /Could not retrieve providers for locking/
      CONSTRAINTS_ERROR = /no available releases match/

      # Handles errors with specific to yarn error codes
      sig { params(error: SharedHelpers::HelperSubprocessFailed).void }
      def handle_helper_subprocess_failed_error(error)
        unless sanitize_message(error.message).match?(RESOLVE_ERROR) &&
               sanitize_message(error.message).match?(CONSTRAINTS_ERROR)
          return
        end

        raise Dependabot::DependencyFileNotResolvable,
              "Error while updating lockfile, " \
              "no matching constraints found."
      end

      sig { params(message: String).returns(String) }
      def sanitize_message(message)
        message.gsub(/\e\[[\d;]*[A-Za-z]/, "").delete("\n").delete("│").squeeze(" ")
      end
    end
  end
end

Dependabot::FileUpdaters
  .register("terraform", Dependabot::Terraform::FileUpdater)
