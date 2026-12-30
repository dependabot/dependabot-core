# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "uri"

require "dependabot/file_updaters"
require "dependabot/file_updaters/base"
require "dependabot/dependency_requirement"
require "dependabot/errors"
require "dependabot/terraform/file_selector"
require "dependabot/shared_helpers"

module Dependabot
  module Terraform
    # Keep Terragrunt registry version changes in the existing Terraform file-update flow.
    # rubocop:disable Metrics/ClassLength
    class FileUpdater < Dependabot::FileUpdaters::Base
      extend T::Sig

      require_relative "file_updater/provider_cli_config_builder"

      include FileSelector

      PRIVATE_MODULE_ERROR = /Could not download module.*code from\n.*\"(?<repo>\S+)\":/
      MODULE_NOT_INSTALLED_ERROR =  /Module not installed.*module\s*\"(?<mod>\S+)\"/m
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
        return update_terragrunt_registry_declaration(new_req, old_req, updated_content) if
          new_req.source_string("type") == "registry" && terragrunt_file?(T.must(new_req.file))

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

      sig do
        params(
          new_req: Dependabot::DependencyRequirement,
          old_req: T.nilable(Dependabot::DependencyRequirement),
          updated_content: String
        ).void
      end
      def update_terragrunt_registry_declaration(new_req, old_req, updated_content)
        old_req = T.must(old_req)
        old_requirement = T.must(old_req.requirement_string)
        new_requirement = T.must(new_req.requirement_string)
        hostname = T.must(old_req.source_string("registry_hostname"))
        encoded_new_requirement = URI.encode_www_form_component(new_requirement)
        module_identifier = T.must(old_req.source_string("module_identifier"))
        source_pattern = terragrunt_registry_source_pattern(hostname, module_identifier)
        code_content, structural_content = hcl_code_contents(updated_content)
        source_block = terragrunt_registry_source_block(code_content, structural_content, source_pattern)
        return unless source_block

        block_range, source_match = source_block

        update_terragrunt_source_matches(
          updated_content,
          source_match,
          block_range.begin,
          old_requirement,
          encoded_new_requirement
        )
      end

      sig do
        params(code_content: String, structural_content: String, source_pattern: Regexp)
          .returns(T.nilable([T::Range[Integer], MatchData]))
      end
      def terragrunt_registry_source_block(code_content, structural_content, source_pattern)
        terragrunt_terraform_block_ranges(structural_content).each do |range|
          code_block = T.must(code_content[range])
          structural_block = T.must(structural_content[range])
          source_match = regexp_matches(code_block, source_pattern).find do |match|
            direct_terraform_attribute?(structural_block, match.begin(:source))
          end
          return [range, source_match] if source_match
        end

        nil
      end

      sig { params(structural_block: String, source_offset: Integer).returns(T::Boolean) }
      def direct_terraform_attribute?(structural_block, source_offset)
        return false unless T.must(structural_block[source_offset]) == "s"

        preceding_content = T.must(structural_block[0...source_offset])
        preceding_content.count("{") - preceding_content.count("}") == 1
      end

      sig do
        params(
          updated_content: String,
          source_match: MatchData,
          block_offset: Integer,
          old_requirement: String,
          encoded_new_requirement: String
        ).void
      end
      def update_terragrunt_source_matches(
        updated_content,
        source_match,
        block_offset,
        old_requirement,
        encoded_new_requirement
      )
        query_offset = block_offset + source_match.begin(:query)

        updated_query, changed = update_terragrunt_query(
          T.must(source_match[:query]),
          old_requirement,
          encoded_new_requirement
        )
        return unless changed

        range = query_offset...(block_offset + source_match.end(:query))
        updated_content[range] = updated_query
      end

      sig { params(content: String).returns([String, String]) }
      def hcl_code_contents(content)
        characters = content.chars
        code_characters = characters.dup
        structural_characters = characters.dup
        index = 0

        while index < characters.length
          if line_comment_start?(characters, index)
            end_index = line_comment_end(characters, index)
            mask_hcl_range(code_characters, index, end_index)
            mask_hcl_range(structural_characters, index, end_index)
            index = end_index
          elsif block_comment_start?(characters, index)
            end_index = block_comment_end(characters, index)
            mask_hcl_range(code_characters, index, end_index)
            mask_hcl_range(structural_characters, index, end_index)
            index = end_index
          elsif (heredoc_end = heredoc_end_index(characters, index))
            mask_hcl_range(code_characters, index, heredoc_end)
            mask_hcl_range(structural_characters, index, heredoc_end)
            index = heredoc_end
          elsif quote_character?(T.must(characters[index]))
            end_index = quoted_string_end(characters, index)
            mask_hcl_range(structural_characters, index, end_index)
            index = end_index
          else
            index += 1
          end
        end

        [code_characters.join, structural_characters.join]
      end

      sig { params(characters: T::Array[String], index: Integer).returns(T::Boolean) }
      def line_comment_start?(characters, index)
        T.must(characters[index]) == "#" ||
          (index + 1 < characters.length &&
            T.must(characters[index]) == "/" && T.must(characters[index + 1]) == "/")
      end

      sig { params(characters: T::Array[String], index: Integer).returns(Integer) }
      def line_comment_end(characters, index)
        index += T.must(characters[index]) == "#" ? 1 : 2
        index += 1 while index < characters.length && T.must(characters[index]) != "\n"
        index
      end

      sig { params(characters: T::Array[String], index: Integer).returns(T::Boolean) }
      def block_comment_start?(characters, index)
        index + 1 < characters.length &&
          T.must(characters[index]) == "/" && T.must(characters[index + 1]) == "*"
      end

      sig { params(characters: T::Array[String], index: Integer).returns(Integer) }
      def block_comment_end(characters, index)
        index += 2
        index += 1 while index < characters.length - 1 && !block_comment_end?(characters, index)
        index < characters.length - 1 ? index + 2 : characters.length
      end

      sig { params(characters: T::Array[String], index: Integer).returns(T::Boolean) }
      def block_comment_end?(characters, index)
        T.must(characters[index]) == "*" && T.must(characters[index + 1]) == "/"
      end

      sig { params(characters: T::Array[String], index: Integer).returns(T.nilable(Integer)) }
      def heredoc_end_index(characters, index)
        return unless heredoc_start?(characters, index)

        header = heredoc_header(characters, index)
        return unless header

        terminator, line_start, indentation = header
        heredoc_terminator_index(characters, line_start, terminator, indentation)
      end

      sig { params(characters: T::Array[String], index: Integer).returns(T::Boolean) }
      def heredoc_start?(characters, index)
        characters[index] == "<" && characters[index + 1] == "<"
      end

      sig do
        params(characters: T::Array[String], index: Integer)
          .returns(T.nilable([String, Integer, String]))
      end
      def heredoc_header(characters, index)
        heredoc = T.must(characters[index..]).join.match(/\A<<-?([A-Za-z_][A-Za-z0-9_-]*)/)
        return unless heredoc

        header_end = index + T.must(heredoc[0]).length
        header_end += 1 while header_end < characters.length && T.must(characters[header_end]) != "\n"
        return if header_end == characters.length

        indentation = T.must(heredoc[0]).start_with?("<<-") ? "[ \t]*" : ""
        [T.must(heredoc[1]), header_end + 1, indentation]
      end

      sig do
        params(
          characters: T::Array[String],
          line_start: Integer,
          terminator: String,
          indentation: String
        ).returns(Integer)
      end
      def heredoc_terminator_index(characters, line_start, terminator, indentation)
        while line_start < characters.length
          line_end = line_start
          line_end += 1 while line_end < characters.length && T.must(characters[line_end]) != "\n"
          line = T.must(characters[line_start...line_end]).join
          return line_end + (line_end < characters.length ? 1 : 0) if
            line.match?(/\A#{indentation}#{Regexp.escape(terminator)}[ \t]*\r?\z/)

          line_start = line_end + 1
        end

        characters.length
      end

      sig { params(character: String).returns(T::Boolean) }
      def quote_character?(character)
        character == "\"" || character == "'"
      end

      sig { params(characters: T::Array[String], index: Integer).returns(Integer) }
      def quoted_string_end(characters, index)
        quote = T.must(characters[index])
        index += 1
        while index < characters.length
          if T.must(characters[index]) == "\\"
            index += 2
          elsif escaped_template_marker?(characters, index)
            index += 3
          elsif template_interpolation_start?(characters, index)
            index = template_interpolation_end(characters, index + 2)
          elsif T.must(characters[index]) == quote
            return index + 1
          else
            index += 1
          end
        end

        characters.length
      end

      sig { params(characters: T::Array[String], index: Integer).returns(T::Boolean) }
      def escaped_template_marker?(characters, index)
        index + 2 < characters.length &&
          T.must(characters[index]) == T.must(characters[index + 1]) &&
          (T.must(characters[index]) == "$" || T.must(characters[index]) == "%") &&
          T.must(characters[index + 2]) == "{"
      end

      sig { params(characters: T::Array[String], index: Integer).returns(T::Boolean) }
      def template_interpolation_start?(characters, index)
        index + 1 < characters.length &&
          (T.must(characters[index]) == "$" || T.must(characters[index]) == "%") &&
          T.must(characters[index + 1]) == "{"
      end

      sig { params(characters: T::Array[String], index: Integer).returns(Integer) }
      def template_interpolation_end(characters, index)
        depth = 1
        while index < characters.length
          character = T.must(characters[index])
          if quote_character?(character)
            index = quoted_string_end(characters, index)
            next
          elsif character == "{"
            depth += 1
          elsif character == "}"
            depth -= 1
            return index + 1 if depth.zero?
          end
          index += 1
        end

        characters.length
      end

      sig do
        params(
          characters: T::Array[String],
          start_index: Integer,
          end_index: Integer
        ).void
      end
      def mask_hcl_range(characters, start_index, end_index)
        (start_index...end_index).each do |index|
          character = T.must(characters[index])
          characters[index] = " " unless character == "\n" || character == "\r"
        end
      end

      sig { params(content: String).returns(T::Array[T::Range[Integer]]) }
      def terragrunt_terraform_block_ranges(content)
        ranges = T.let([], T::Array[T::Range[Integer]])
        depth = 0
        index = 0

        while index < content.length
          block_end = terraform_block_end(content, index) if depth.zero?
          if block_end
            ranges << (index...block_end)
            index = block_end
            next
          end

          depth += 1 if content[index] == "{"
          depth -= 1 if content[index] == "}"
          index += 1
        end

        ranges
      end

      sig { params(content: String, index: Integer).returns(T.nilable(Integer)) }
      def terraform_block_end(content, index)
        return unless content[index] == "t"
        return unless index.zero? || !T.must(content[index - 1]).match?(/[[:alnum:]_-]/)

        block_start = /\Aterraform\b\s*\{/.match(content[index..])
        return unless block_start

        opening_brace = index + T.must(T.must(block_start[0]).rindex("{"))
        closing_brace = matching_hcl_brace(content, opening_brace)
        closing_brace && (closing_brace + 1)
      end

      sig { params(content: String, opening_brace: Integer).returns(T.nilable(Integer)) }
      def matching_hcl_brace(content, opening_brace)
        depth = 0
        index = opening_brace

        while index < content.length
          depth += 1 if content[index] == "{"
          if content[index] == "}"
            depth -= 1
            return index if depth.zero?
          end
          index += 1
        end

        nil
      end

      sig { params(content: String, pattern: Regexp).returns(T::Array[MatchData]) }
      def regexp_matches(content, pattern)
        T.let(content.to_enum(:scan, pattern).map { T.cast(Regexp.last_match, MatchData) }, T::Array[MatchData])
      end

      sig { params(hostname: String, module_identifier: String).returns(Regexp) }
      def terragrunt_registry_source_pattern(hostname, module_identifier)
        hostname_pattern =
          if hostname == "registry.terraform.io"
            "(?:#{Regexp.escape(hostname)})?"
          else
            Regexp.escape(hostname)
          end

        %r{
            (?:^[ \t]*|\{[ \t]*)(?<source>source)[\t\r\n ]*=[\t\r\n ]*
          (?<quote>["'])
          (?<address>tfr://#{hostname_pattern}/#{Regexp.escape(module_identifier)}
            (?://[^?"']*)?)
          \?(?<query>(?:\\.|(?!\k<quote>)[^\\\r\n])*)
          \k<quote>
        }ix
      end

      sig do
        params(query: String, old_requirement: String, encoded_new_requirement: String)
          .returns([String, T::Boolean])
      end
      def update_terragrunt_query(query, old_requirement, encoded_new_requirement)
        changed = T.let(false, T::Boolean)
        decoded_query, raw_offsets = decode_terragrunt_query(query)
        updated_query = query.dup

        regexp_matches(decoded_query, /(?:\A|&)(?<key>[^=&]*)=(?<value>[^&]*)/).reverse_each do |match|
          begin
            next unless URI.decode_www_form_component(T.must(match[:key])) == "version"
          rescue ArgumentError
            next
          end

          begin
            next unless URI.decode_www_form_component(T.must(match[:value])) == old_requirement

            changed = true
            value_start = T.must(raw_offsets[match.begin(:value)])
            value_end = T.must(raw_offsets[match.end(:value)])
            updated_query[value_start...value_end] = encoded_new_requirement
          rescue ArgumentError
            next
          end
        end

        [updated_query, changed]
      end

      sig { params(query: String).returns([String, T::Array[Integer]]) }
      def decode_terragrunt_query(query)
        decoded_query = +""
        raw_offsets = T.let([], T::Array[Integer])
        index = 0

        while index < query.length
          escape_match = T.must(query[index..]).match(/\A\\(u[0-9a-fA-F]{4}|U[0-9a-fA-F]{8}|["\\ntr])/)
          if escape_match
            decoded_escape = decode_terragrunt_hcl_escape(T.must(escape_match[1]))
            decoded_escape.each_char do |character|
              decoded_query << character
              raw_offsets << index
            end
            index += T.must(escape_match[0]).length
          else
            decoded_query << T.must(query[index])
            raw_offsets << index
            index += 1
          end
        end

        raw_offsets << query.length
        [decoded_query, raw_offsets]
      end

      sig { params(escape: String).returns(String) }
      def decode_terragrunt_hcl_escape(escape)
        case escape
        when "n" then "\n"
        when "r" then "\r"
        when "t" then "\t"
        when '"' then '"'
        when "\\" then "\\"
        else
          escape.delete_prefix("u").delete_prefix("U").to_i(16).chr(Encoding::UTF_8)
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

        base_dir = T.must(dependency_files.first).directory
        SharedHelpers.in_a_temporary_repo_directory(base_dir, repo_contents_path) do
          # Determine the provider using the original manifest files
          platforms = architecture_type.map { |arch| "-platform=#{arch}" }.join(" ")

          # Update the provider requirements in case the previous requirement doesn't allow the new version
          updated_manifest_files.each { |f| File.write(f.name, f.content) }

          File.write(".terraform.lock.hcl", lockfile_dependency_removed)

          SharedHelpers.run_shell_command(
            "terraform providers lock #{platforms} #{provider_source}",
            fingerprint: "terraform providers lock <platforms> <provider_source>",
            env: terraform_env
          )

          updated_lockfile = File.read(".terraform.lock.hcl")
          updated_dependency = T.cast(updated_lockfile.scan(declaration_regex).first, String)

          # The lockfile may have no entry for this provider, for example because it was generated by OpenTofu,
          # which records providers under registry.opentofu.org. There is then nothing in it to update.
          original_dependency = content.scan(declaration_regex).first
          next unless original_dependency

          # Terraform will occasionally update h1 hashes without updating the version of the dependency
          # Here we make sure the dependency's version actually changes in the lockfile
          unless T.cast(updated_dependency.scan(declaration_regex).first, String).scan(/^\s*version\s*=.*/) ==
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

    # rubocop:enable Metrics/ClassLength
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
