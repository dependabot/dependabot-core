# typed: strict
# frozen_string_literal: true

require "open3"
require "sorbet-runtime"

require "dependabot/dependency"
require "dependabot/uv/requirement_parser"
require "dependabot/uv/file_fetcher"
require "dependabot/uv/file_parser/python_requirement_parser"
require "dependabot/uv/file_updater"
require "dependabot/shared_helpers"
require "dependabot/uv/language_version_manager"
require "dependabot/uv/native_helpers"
require "dependabot/uv/name_normaliser"
require "dependabot/uv/authed_url_builder"
require "dependabot/python/dependency_hashes"

module Dependabot
  module Uv
    class FileUpdater
      # rubocop:disable-next Metrics/ClassLength
      class CompileFileUpdater
        extend T::Sig

        require_relative "requirement_replacer"
        require_relative "requirement_file_updater"
        require_relative "lock_file_error_handler"

        UNSAFE_PACKAGES = %w(setuptools distribute pip).freeze
        INCOMPATIBLE_VERSIONS_REGEX = /There are incompatible versions in the resolved dependencies:.*\z/m
        WARNINGS = /\s*# WARNING:.*\Z/m
        UNSAFE_NOTE = /\s*# The following packages are considered to be unsafe.*\Z/m
        RESOLVER_REGEX = /(?<=--resolver=)(\w+)/
        NATIVE_COMPILATION_ERROR =
          "pip._internal.exceptions.InstallationSubprocessError: Getting requirements to build wheel exited with 1"
        PYTHON_VERSION_REGEX = /--python-version[=\s]+(?<version>\d+\.\d+(?:\.\d+)?)/

        sig { returns(T::Array[Dependabot::Dependency]) }
        attr_reader :dependencies

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        attr_reader :dependency_files

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig do
          params(
            dependencies: T::Array[Dependabot::Dependency],
            dependency_files: T::Array[Dependabot::DependencyFile],
            credentials: T::Array[Dependabot::Credential],
            index_urls: T.nilable(T::Array[T.nilable(String)])
          ).void
        end
        def initialize(dependencies:, dependency_files:, credentials:, index_urls: nil)
          @dependencies = dependencies
          @dependency_files = dependency_files
          @credentials = credentials
          @index_urls = index_urls
          @build_isolation = T.let(true, T::Boolean)
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def updated_dependency_files
          @updated_dependency_files ||= T.let(
            fetch_updated_dependency_files,
            T.nilable(T::Array[Dependabot::DependencyFile])
          )
        end

        private

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def fetch_updated_dependency_files
          updated_compiled_files = compile_new_requirement_files
          updated_manifest_files = update_manifest_files

          updated_files = updated_compiled_files + updated_manifest_files
          updated_uncompiled_files = update_uncompiled_files(updated_files)

          [
            *updated_manifest_files,
            *updated_compiled_files,
            *updated_uncompiled_files
          ]
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def compile_new_requirement_files
          SharedHelpers.in_a_temporary_directory do
            write_updated_dependency_files
            language_version_manager.install_required_python

            filenames_to_compile.each do |filename|
              compile_file(filename)
            end

            # Remove any .python-version file before parsing the reqs
            FileUtils.remove_entry(".python-version", true)

            dependency_files.filter_map do |file|
              next unless file.name.end_with?(".txt")
              next unless pip_compile_output?(file)

              updated_content = File.read(file.name)

              updated_content =
                post_process_compiled_file(updated_content, file)
              next if updated_content == file.content

              file.dup.tap { |f| f.content = updated_content }
            end
          end
        end

        sig { params(filename: String).void }
        def compile_file(filename)
          # Shell out to pip-compile, generate a new set of requirements.
          # This is slow, as pip-compile needs to do installs.
          options = compile_options(filename)
          options_fingerprint = compile_options_fingerprint(options)

          upgrade_options = dependencies.map do |dep|
            "-P #{SharedHelpers.escape_command("#{dep.name}==#{dep.version}")}"
          end.join(" ")
          fingerprint_upgrade_options = dependencies.map do
            "-P <dependency_name>==<dependency_version>"
          end.join(" ")

          escaped_command = SharedHelpers.escape_command("pyenv exec uv pip compile #{options}")
          name_part = "#{escaped_command} #{upgrade_options} #{SharedHelpers.escape_command(filename)}"
          fingerprint_command = SharedHelpers.escape_command(
            "pyenv exec uv pip compile #{options_fingerprint}"
          )
          fingerprint = "#{fingerprint_command} #{fingerprint_upgrade_options} <filename>"

          run_uv_compile_command(
            name_part,
            allow_unsafe_shell_command: true,
            fingerprint: fingerprint
          )
        rescue SharedHelpers::HelperSubprocessFailed => e
          retry_count ||= 0
          retry_count += 1
          if compilation_error?(e) && retry_count <= 1
            @build_isolation = false
            retry
          end

          error_handler.handle_uv_error(e)
        end

        sig { params(error: SharedHelpers::HelperSubprocessFailed).returns(T::Boolean) }
        def compilation_error?(error)
          error.message.include?(NATIVE_COMPILATION_ERROR)
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def update_manifest_files
          dependency_files.filter_map do |file|
            next unless file.name.end_with?(".in")

            file = file.dup
            updated_content = dependencies.reduce(T.must(file.content)) do |content, dep|
              update_dependency_requirement(file, dep, content)
            end
            next if updated_content == file.content

            file.content = updated_content
            file
          end
        end

        sig do
          params(updated_files: T::Array[Dependabot::DependencyFile]).returns(T::Array[Dependabot::DependencyFile])
        end
        def update_uncompiled_files(updated_files)
          updated_filenames = updated_files.map(&:name)
          files = dependency_files
                  .reject { |file| updated_filenames.include?(file.name) }

          RequirementFileUpdater.new(
            dependencies: uncompiled_dependencies(updated_filenames),
            dependency_files: files,
            credentials: credentials,
            index_urls: @index_urls
          ).updated_dependency_files
        end

        sig { params(updated_filenames: T::Array[String]).returns(T::Array[Dependabot::Dependency]) }
        def uncompiled_dependencies(updated_filenames)
          dependencies.filter_map do |dep|
            new_reqs = dep.requirements.reject { |r| updated_filenames.include?(r.file) }
            next if new_reqs.none?

            old_reqs = T.must(dep.previous_requirements).reject { |r| updated_filenames.include?(r.file) }
            Dependency.new(
              name: dep.name,
              version: dep.version,
              requirements: new_reqs,
              package_manager: dep.package_manager,
              previous_version: dep.previous_version,
              previous_requirements: old_reqs,
              directory: dep.directory,
              subdependency_metadata: dep.subdependency_metadata,
              removed: dep.removed?
            )
          end
        end
        sig do
          params(
            cmd: String,
            fingerprint: String,
            env: T.nilable(T::Hash[String, String]),
            allow_unsafe_shell_command: T::Boolean
          ).returns(String)
        end
        def run_command(cmd, fingerprint:, env: python_env, allow_unsafe_shell_command: false)
          SharedHelpers.run_shell_command(
            cmd,
            env: env,
            allow_unsafe_shell_command: allow_unsafe_shell_command,
            fingerprint: fingerprint,
            stderr_to_stdout: true
          )
        rescue SharedHelpers::HelperSubprocessFailed => e
          stdout = e.message

          if stdout.match?(INCOMPATIBLE_VERSIONS_REGEX)
            raise DependencyFileNotResolvable, stdout.match(INCOMPATIBLE_VERSIONS_REGEX)
          end

          error_handler.handle_uv_error(e)
        end

        sig { params(command: String, fingerprint: String, allow_unsafe_shell_command: T::Boolean).returns(String) }
        def run_uv_compile_command(command, fingerprint:, allow_unsafe_shell_command: false)
          run_command(
            "pyenv local #{language_version_manager.python_major_minor}",
            fingerprint: "pyenv local <python_major_minor>"
          )

          run_command(
            command,
            allow_unsafe_shell_command: allow_unsafe_shell_command,
            fingerprint: fingerprint
          )
        end

        sig { returns(T::Hash[String, T.untyped]) }
        def python_env
          env = {}

          # Handle Apache Airflow 1.10.x installs
          if dependency_files.any? { |f| T.must(f.content).include?("apache-airflow") }
            if dependency_files.any? { |f| T.must(f.content).include?("unidecode") }
              env["AIRFLOW_GPL_UNIDECODE"] = "yes"
            else
              env["SLUGIFY_USES_TEXT_UNIDECODE"] = "yes"
            end
          end

          env
        end

        sig { returns(LockFileErrorHandler) }
        def error_handler
          @error_handler ||= T.let(LockFileErrorHandler.new, T.nilable(LockFileErrorHandler))
        end

        sig { void }
        def write_updated_dependency_files
          dependency_files.each do |file|
            path = file.name
            FileUtils.mkdir_p(Pathname.new(path).dirname)
            File.write(path, freeze_dependency_requirements(file))
          end

          # Overwrite the .python-version with updated content
          File.write(".python-version", language_version_manager.python_major_minor)
        end

        sig { params(file: Dependabot::DependencyFile).returns(T.nilable(String)) }
        def freeze_dependency_requirements(file)
          return file.content unless file.name.end_with?(".in") || dependency_requirement_file?(file)

          dependencies.reduce(T.must(file.content)) do |content, dep|
            old_req = dep.previous_requirements&.find { |r| r.file == file.name }
            next content unless old_req
            next content if old_req.requirement_string == "==#{dep.version}"

            RequirementReplacer.new(
              content: content,
              dependency_name: dep.name,
              old_requirement: old_req.requirement_string,
              new_requirement: "==#{dep.version}",
              index_urls: @index_urls,
              dependency_file_name: file.name
            ).updated_content
          end
        end

        sig { params(file: Dependabot::DependencyFile).returns(T::Boolean) }
        def dependency_requirement_file?(file)
          has_updated_requirement = dependencies.any? do |dependency|
            dependency.previous_requirements&.any? { |requirement| requirement.file == file.name }
          end
          return false unless has_updated_requirement

          dependency_files.any? do |manifest|
            next false unless manifest.name.end_with?(".in")

            T.must(manifest.content).each_line.any? do |line|
              path = constraint_path_from_line(line)
              path && normalized_constraint_path(path, manifest) == Pathname.new(file.name).cleanpath.to_s
            end
          end
        end

        sig { params(line: String).returns(T.nilable(String)) }
        def constraint_path_from_line(line)
          match = line.match(
            /^\s*(?:-c|--constraint)(?:\s+|=)(?:"(?<double>[^"]+)"|'(?<single>[^']+)'|(?<plain>[^\s'"]+))/
          )
          match && (match[:double] || match[:single] || match[:plain])
        end

        sig { params(path: String, manifest: Dependabot::DependencyFile).returns(String) }
        def normalized_constraint_path(path, manifest)
          path = File.join(File.dirname(manifest.name), path) unless Pathname.new(path).absolute?
          Pathname.new(path).cleanpath.to_s
        end

        sig do
          params(
            file: Dependabot::DependencyFile,
            dependency: Dependabot::Dependency,
            content: String
          ).returns(String)
        end
        def update_dependency_requirement(file, dependency, content)
          return content unless file.name.end_with?(".in")

          old_req = dependency.previous_requirements&.find { |r| r.file == file.name }
          new_req = dependency.requirements.find { |r| r.file == file.name }
          return content unless old_req&.requirement_string
          return content if old_req == new_req

          RequirementReplacer.new(
            content: content,
            dependency_name: dependency.name,
            old_requirement: old_req.requirement_string,
            new_requirement: T.must(T.must(new_req).requirement_string),
            index_urls: @index_urls,
            dependency_file_name: file.name
          ).updated_content
        end

        sig { params(updated_content: String, file: Dependabot::DependencyFile).returns(String) }
        def post_process_compiled_file(updated_content, file)
          content = replace_header_with_original(updated_content, T.must(file.content))
          content = remove_new_warnings(content, T.must(file.content))
          content = update_hashes_if_required(content, T.must(file.content))
          content = scrub_index_url_credentials(content)
          replace_absolute_file_paths(content, T.must(file.content))
        end

        # Index URLs are passed to `uv pip compile` with credentials embedded so
        # the private index can be fetched, and uv emits those URLs verbatim
        # into the compiled file when `--emit-index-url` is active. Strip any
        # userinfo so tokens are never written into the regenerated file.
        sig { params(content: String).returns(String) }
        def scrub_index_url_credentials(content)
          content.gsub(%r{^(--(?:extra-)?index-url[= ]https?://)[^/\s]+@}, "\\1")
        end

        sig { params(updated_content: String, original_content: String).returns(String) }
        def replace_header_with_original(updated_content, original_content)
          original_header_lines =
            original_content.lines.take_while { |l| l.start_with?("#") }

          updated_content_lines =
            updated_content.lines.drop_while { |l| l.start_with?("#") }

          [*original_header_lines, *updated_content_lines].join
        end

        sig { params(updated_content: String, original_content: String).returns(String) }
        def replace_absolute_file_paths(updated_content, original_content)
          content = updated_content

          update_count = 0
          original_content.lines.each do |original_line|
            next unless original_line.start_with?("-e")
            next update_count += 1 if updated_content.include?(original_line)

            line_to_update =
              updated_content.lines
                             .select { |l| l.start_with?("-e") }
                             .at(update_count)
            raise "Mismatch in editable requirements!" unless line_to_update

            content = content.gsub(line_to_update, original_line)
            update_count += 1
          end

          content
        end

        sig { params(updated_content: String, original_content: String).returns(String) }
        def remove_new_warnings(updated_content, original_content)
          content = updated_content

          content = content.sub(WARNINGS, "\n") if content.match?(WARNINGS) && !original_content.match?(WARNINGS)

          if content.match?(UNSAFE_NOTE) &&
             !original_content.match?(UNSAFE_NOTE)
            content = content.sub(UNSAFE_NOTE, "\n")
          end

          content
        end

        sig { params(updated_content: String, original_content: String).returns(String) }
        def update_hashes_if_required(updated_content, original_content)
          deps_to_update =
            deps_to_augment_hashes_for(updated_content, original_content)

          updated_content_with_hashes = updated_content
          deps_to_update.each do |mtch|
            updated_string = mtch.to_s.sub(
              RequirementParser::HASHES,
              package_hashes_for(
                name: mtch.named_captures.fetch("name"),
                version: mtch.named_captures.fetch("version"),
                algorithm: mtch.named_captures.fetch("algorithm")
              ).sort.join(T.must(hash_separator(mtch.to_s)))
            )

            updated_content_with_hashes = updated_content_with_hashes
                                          .gsub(mtch.to_s, updated_string)
          end
          updated_content_with_hashes
        end

        sig { params(updated_content: String, original_content: String).returns(T::Array[T.untyped]) }
        def deps_to_augment_hashes_for(updated_content, original_content)
          regex = /^#{RequirementParser::INSTALL_REQ_WITH_REQUIREMENT}/o

          new_matches = []
          updated_content.scan(regex) { new_matches << Regexp.last_match }

          old_matches = []
          original_content.scan(regex) { old_matches << Regexp.last_match }

          new_deps = []
          changed_hashes_deps = []

          new_matches.each do |mtch|
            old_match = matching_old_requirement(old_matches, mtch)

            next new_deps << mtch unless old_match

            old_hashes = old_match.named_captures["hashes"]
            new_hashes = mtch.named_captures["hashes"]
            # `uv export` writes an entry without hashes when the package's index publishes none
            next unless old_hashes && new_hashes

            changed_hashes_deps << mtch if new_hashes.split("--hash").count < old_hashes.split("--hash").count
          end

          return [] if changed_hashes_deps.none?

          [*new_deps, *changed_hashes_deps]
        end

        # A package can be listed more than once, for example once per platform when each platform resolves from its
        # own index, so compare with the entry for the same version before falling back to the first one of that name.
        sig { params(old_matches: T::Array[MatchData], mtch: MatchData).returns(T.nilable(MatchData)) }
        def matching_old_requirement(old_matches, mtch)
          same_name = old_matches.select { |m| m.named_captures["name"] == mtch.named_captures["name"] }
          same_name.find { |m| m.named_captures["version"] == mtch.named_captures["version"] } || same_name.first
        end

        sig { params(name: String, version: String, algorithm: String).returns(T::Array[String]) }
        def package_hashes_for(name:, version:, algorithm:)
          index_urls = @index_urls || [nil]
          hashes = []

          index_urls.each do |index_url|
            args = [name, version, algorithm]
            args << index_url if index_url

            begin
              helper_result = SharedHelpers.run_helper_subprocess(
                command: "pyenv exec python3 #{NativeHelpers.python_helper_path}",
                function: "get_dependency_hash",
                args: args
              )

              # Skip this index if helper returned nil (can happen with unavailable registries)
              next if helper_result.nil?

              native_helper_hashes = Python::DependencyHashes.from_helper_result(helper_result)
                                                             .map { |hash| "--hash=#{algorithm}:#{hash}" }

              hashes.concat(native_helper_hashes)
            rescue SharedHelpers::HelperSubprocessFailed => e
              raise unless e.error_class.include?("PackageNotFoundError")

              next
            end
          end

          raise DependencyFileNotResolvable, "Unable to find hashes for package #{name}" if hashes.empty?

          hashes
        end

        sig { params(requirement_string: String).returns(T.nilable(String)) }
        def hash_separator(requirement_string)
          hash_regex = RequirementParser::HASH
          return unless requirement_string.match?(hash_regex)

          current_separator =
            requirement_string
            .match(/#{hash_regex}((?<separator>\s*\\?\s*?)#{hash_regex})*/)
            &.named_captures&.fetch("separator")

          default_separator =
            requirement_string
            .match(RequirementParser::HASH)
            &.pre_match&.match(/(?<separator>\s*\\?\s*?)\z/)
            &.named_captures&.fetch("separator")

          current_separator || default_separator
        end

        sig { params(options: String).returns(String) }
        def compile_options_fingerprint(options)
          options.sub(
            /--output-file=\S+/, "--output-file=<output_file>"
          ).sub(
            /--index-url=\S+/, "--index-url=<index_url>"
          ).sub(
            /--extra-index-url=\S+/, "--extra-index-url=<extra_index_url>"
          ).sub(
            /--python-version=\S+/, "--python-version=<python_version>"
          )
        end

        sig { params(filename: String).returns(String) }
        def compile_options(filename)
          options = @build_isolation ? ["--build-isolation"] : ["--no-build-isolation"]
          options += compile_index_options

          if (requirements_file = compiled_file_for_filename(filename))
            options += uv_compile_options_from_compiled_file(requirements_file)
          end

          options.join(" ")
        end

        sig { params(requirements_file: Dependabot::DependencyFile).returns(T::Array[String]) }
        def uv_compile_options_from_compiled_file(requirements_file)
          content = T.must(requirements_file.content)
          options = ["--output-file=#{requirements_file.name}"]
          options << "--emit-index-url" if content.include?("index-url http")
          options << "--generate-hashes" if content.include?("--hash=sha")
          options << "--no-annotate" unless content.include?("# via ")
          options << "--pre" if content.include?("--pre")
          options << "--no-strip-extras" if content.include?("--no-strip-extras")
          options << "--emit-build-options" if content.include?("--no-binary") || content.include?("--only-binary")
          options << "--universal" if content.include?("--universal")

          python_version_option = extract_python_version_option(content)
          options << python_version_option if python_version_option

          options.compact
        end

        sig { params(content: String).returns(T.nilable(String)) }
        def extract_python_version_option(content)
          return unless (match = PYTHON_VERSION_REGEX.match(content))

          "--python-version=#{match[:version]}"
        end

        sig { returns(T::Array[String]) }
        def compile_index_options
          credentials
            .select { |cred| cred["type"] == "python_index" }
            .map do |cred|
              authed_url = AuthedUrlBuilder.authed_url(credential: cred)

              if cred.replaces_base?
                "--index-url=#{authed_url}"
              else
                "--extra-index-url=#{authed_url}"
              end
            end
        end

        sig { params(content: String).returns(T::Boolean) }
        def includes_unsafe_packages?(content)
          UNSAFE_PACKAGES.any? { |n| content.match?(/^#{Regexp.quote(n)}==/) }
        end

        sig { returns(T::Array[String]) }
        def filenames_to_compile
          files_from_reqs = dependencies.flat_map do |dep|
            dep.requirements.filter_map(&:file).select { |fn| fn.end_with?(".in") }
          end

          files_from_compiled_files =
            compile_files.map(&:name).select do |fn|
              compiled_file = compiled_file_for_filename(fn)
              compiled_file_includes_dependency?(compiled_file)
            end

          filenames = [*files_from_reqs, *files_from_compiled_files].uniq

          order_filenames_for_compilation(filenames)
        end

        sig { params(filename: String).returns(T.nilable(Dependabot::DependencyFile)) }
        def compiled_file_for_filename(filename)
          compiled_file =
            compiled_files
            .find { |f| T.must(f.content).match?(output_file_regex(filename)) }

          compiled_file ||=
            compiled_files
            .find { |f| f.name == filename.gsub(/\.in$/, ".txt") }

          compiled_file
        end

        sig { params(file: Dependabot::DependencyFile).returns(T::Boolean) }
        def pip_compile_output?(file)
          compile_files.any? { |manifest| compiled_file_for_filename(manifest.name) == file }
        end

        sig { params(filename: T.any(String, Symbol)).returns(String) }
        def output_file_regex(filename)
          "--output-file[=\s]+.*\s#{Regexp.escape(filename)}\s*$"
        end

        sig { params(compiled_file: T.nilable(Dependabot::DependencyFile)).returns(T::Boolean) }
        def compiled_file_includes_dependency?(compiled_file)
          return false unless compiled_file

          regex = RequirementParser::INSTALL_REQ_WITH_REQUIREMENT

          matches = []
          T.must(compiled_file.content).scan(regex) { matches << Regexp.last_match }
          matches.any? { |match| dependency_names.include?(normalise(match[:name])) }
        end

        sig { returns(T::Array[String]) }
        def dependency_names
          dependencies.map { |dep| normalise(dep.name) }
        end

        sig { params(name: String).returns(String) }
        def normalise(name)
          NameNormaliser.normalise(name)
        end

        # If the files we need to update require one another then we need to
        # update them in the right order
        sig { params(filenames: T::Array[String]).returns(T::Array[String]) }
        def order_filenames_for_compilation(filenames)
          ordered_filenames = T.let([], T::Array[String])

          while (remaining_filenames = filenames - ordered_filenames).any?
            ordered_filenames +=
              remaining_filenames
              .reject do |fn|
                unupdated_reqs = (requirement_map[fn] || []) - ordered_filenames
                unupdated_reqs.intersect?(filenames)
              end
          end

          ordered_filenames
        end

        sig { returns(T::Hash[String, T::Array[String]]) }
        def requirement_map
          child_req_regex = Python::SharedFileFetcher::CHILD_REQUIREMENT_REGEX
          @requirement_map ||= T.let(
            compile_files.each_with_object({}) do |file, req_map|
              paths = T.must(file.content).scan(child_req_regex).flatten
              current_dir = File.dirname(file.name)

              req_map[file.name] =
                paths.map do |path|
                  path = File.join(current_dir, path) if current_dir != "."
                  path = Pathname.new(path).cleanpath.to_path
                  path = path.gsub(/\.txt$/, ".in")
                  next if path == file.name

                  path
                end.uniq.compact
            end,
            T.nilable(T::Hash[String, T::Array[String]])
          )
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

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def compile_files
          dependency_files.select { |f| f.name.end_with?(".in") }
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def compiled_files
          dependency_files.select { |f| f.name.end_with?(".txt") }
        end
      end
    end
  end
end
