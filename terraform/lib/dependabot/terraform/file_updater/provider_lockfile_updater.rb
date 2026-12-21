# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/shared_helpers"
require "dependabot/terraform/file_updater"

module Dependabot
  module Terraform
    class FileUpdater < Dependabot::FileUpdaters::Base
      class ProviderLockfileUpdater
        extend T::Sig

        sig do
          params(
            dependency: Dependabot::Dependency,
            terraform_env: T::Hash[String, String]
          ).void
        end
        def initialize(dependency:, terraform_env:)
          @dependency = dependency
          @terraform_env = terraform_env
        end

        sig do
          params(
            content: String,
            provider_source: String,
            platforms: String,
            local_name: T.nilable(String),
            declaration_regex: Regexp
          ).returns([String, T.nilable(String)])
        end
        def update(content:, provider_source:, platforms:, local_name:, declaration_regex:)
          override_path = T.let(nil, T.nilable(String))
          lockfile_content = T.let(nil, T.nilable(String))
          override_files = Dir.glob(["override.tf", "*_override.tf", "override.tf.json", "*_override.tf.json"])
          begin
            if local_name
              override_path = override_filename(override_files.max)
              create_override(override_path, provider_source, local_name)
            end
            File.write(".terraform.lock.hcl", content)
            SharedHelpers.run_shell_command(
              "terraform providers lock #{platforms} #{provider_source}",
              fingerprint: "terraform providers lock <platforms> <provider_source>",
              env: terraform_env
            )
            lockfile_content = File.read(".terraform.lock.hcl")
          ensure
            File.unlink(override_path) if override_path
          end

          verified_lockfile = if local_name
                                verify_locked_provider_version(
                                  provider_source,
                                  platforms,
                                  lockfile_content,
                                  declaration_regex
                                )
                              end
          [lockfile_content, verified_lockfile]
        end

        private

        sig { returns(Dependabot::Dependency) }
        attr_reader :dependency

        sig { returns(T::Hash[String, String]) }
        attr_reader :terraform_env

        sig { params(path: String, provider_source: String, local_name: String).void }
        def create_override(path, provider_source, local_name)
          override_contents = "terraform {\n  required_providers {\n    #{local_name} = { " \
                              "source = #{provider_source.dump}, " \
                              "version = #{('= ' + T.must(dependency.version)).dump} }\n  }\n}\n"
          File.open(path, "wx") { |file| file.write(override_contents) }
        end

        sig { params(last_override: T.nilable(String)).returns(String) }
        def override_filename(last_override)
          suffix = "_dependabot_generated_override.tf"
          return "zzzz#{suffix}" unless last_override
          return "#{last_override}#{suffix}" if last_override.bytesize + suffix.bytesize <= 255

          prefix = +""
          last_override.each_char do |character|
            break if prefix.bytesize + character.bytesize > 255 - suffix.bytesize - 4

            prefix << character
          end
          until prefix.empty?
            character = T.must(prefix.slice!(-1))
            codepoint = character.ord + 1
            codepoint = 0xE000 if (0xD800..0xDFFF).cover?(codepoint)
            codepoint += 1 if codepoint == 47
            next if codepoint > 0x10FFFF

            return "#{prefix}#{codepoint.chr(Encoding::UTF_8)}#{suffix}"
          end
          raise Dependabot::DependencyFileNotResolvable, "Cannot create a later Terraform override filename"
        end

        sig do
          params(
            provider_source: String,
            platforms: String,
            lockfile_content: String,
            declaration_regex: Regexp
          ).returns(String)
        end
        def verify_locked_provider_version(provider_source, platforms, lockfile_content, declaration_regex)
          File.write(".terraform.lock.hcl", lockfile_content)
          SharedHelpers.run_shell_command(
            "terraform providers lock #{platforms} #{provider_source}",
            fingerprint: "terraform providers lock <platforms> <provider_source>",
            env: terraform_env
          )
          verified_lockfile = File.read(".terraform.lock.hcl")
          verified_entry = T.cast(
            verified_lockfile.scan(declaration_regex).first,
            T.nilable(String)
          )
          verified_version = verified_entry&.match(/^\s*version\s*=\s*"([^"]+)"/)&.captures&.first
          return verified_lockfile if verified_version == dependency.version

          raise Dependabot::DependencyFileNotResolvable,
                "Terraform locked #{provider_source} to #{verified_version}, expected #{dependency.version}"
        rescue SharedHelpers::HelperSubprocessFailed => e
          FileUpdaterErrorHandler.new.handle_verification_error(e)
          raise
        end
      end
    end
  end
end
