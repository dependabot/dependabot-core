# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "json"
require "open3"
require "securerandom"
require "pathname"
require "dependabot/shared_helpers"
require "dependabot/terraform/file_updater"

module Dependabot
  module Terraform
    class FileUpdater < Dependabot::FileUpdaters::Base
      class LocalModuleGraphInspector
        extend T::Sig

        DEFAULT_REGISTRY = "registry.terraform.io"
        DEFAULT_NAMESPACE = "hashicorp"

        sig { params(constraint: String, selected_version: String).returns(T::Boolean) }
        def self.exact_selected_version_constraint?(constraint, selected_version)
          exact_version = Terraform::Version.new(selected_version)
          constraint.split(",").any? do |part|
            Terraform::Requirement.parse(part.strip) == ["=", exact_version]
          end
        end

        sig { params(parsed: Object).returns(T::Boolean) }
        def self.json_value_declares_providers?(parsed)
          return true unless parsed.is_a?(Hash)

          contains_required_providers?(T.cast(parsed.fetch("terraform", nil), Object))
        end

        sig { params(filename: String).returns(T::Boolean) }
        def self.root_override_file?(filename)
          filename.match?(%r{(?:\A|/)(?:[^/]*_)?override\.tf\z})
        end

        sig { params(filename: String).returns(T::Boolean) }
        def self.root_json_override_file?(filename)
          filename.match?(%r{(?:\A|/)(?:[^/]*_)?override\.tf\.json\z})
        end

        sig { params(value: T.nilable(Object)).returns(T::Boolean) }
        def self.contains_required_providers?(value)
          case value
          when Hash
            value.key?("required_providers") ||
              value.values.any? { |entry| contains_required_providers?(T.cast(entry, T.nilable(Object))) }
          when Array
            value.any? { |entry| contains_required_providers?(T.cast(entry, T.nilable(Object))) }
          else
            false
          end
        end

        sig { params(parsed: Object).returns(T::Boolean) }
        def self.module_calls?(parsed)
          return false unless parsed.is_a?(Hash)

          modules = T.cast(parsed.fetch("module", {}), Object)
          !modules.nil? && modules != {} && modules != []
        end

        sig { params(parsed_files: T::Hash[String, Object], root: String).returns(T::Boolean) }
        def self.child_module_has_override_file?(parsed_files, root)
          parsed_files.keys.any? do |filename|
            File.dirname(filename) != root &&
              (root_override_file?(filename) || root_json_override_file?(filename))
          end
        end

        sig { params(parsed_files: T::Hash[String, Object], target: String).returns(T::Boolean) }
        def self.module_graph_has_legacy_provider_version?(parsed_files, target)
          parsed_files.group_by { |filename, _parsed| File.dirname(filename) }.any? do |_directory, files|
            local_names = files.flat_map do |filename, parsed|
              provider_names_for_target(parsed, filename, target)
            end
            local_names << T.must(target.split("/").last)

            files.any? do |filename, parsed|
              legacy_provider_block_names(parsed, filename).any? { |name| local_names.include?(name) }
            end
          end
        rescue ArgumentError, TypeError
          true
        end

        sig { params(value: Object, context: String, target: String).returns(T::Array[String]) }
        def self.provider_names_for_target(value, context, target)
          fields = object_hash(value, context)
          default_terraform = context.end_with?(".json") ? {} : []
          terraform = fields.fetch("terraform", default_terraform)
          terraform_blocks(terraform, context).flat_map do |raw_block|
            block = object_hash(raw_block, "#{context} terraform")
            required_providers = block.fetch("required_providers", {})
            provider_entries(required_providers, context).filter_map do |entry|
              provider_name_for_source(entry, context, target)
            end
          end
        end

        sig { params(value: Object, context: String).returns(T::Array[Object]) }
        def self.terraform_blocks(value, context)
          return collection_entries(value, "#{context} terraform") unless context.end_with?(".json")

          case value
          when Hash then [value]
          when Array then value.map { |entry| T.cast(entry, Object) }
          else raise TypeError, "#{context} terraform must be an object or array"
          end
        end

        sig { params(value: Object, context: String).returns(T::Array[Object]) }
        def self.provider_entries(value, context)
          return object_hash(value, "#{context} required_providers").to_a if context.end_with?(".json")

          collection_entries(value, "#{context} required_providers")
            .flat_map { |group| collection_entries(group, "#{context} required_providers") }
        end

        sig { params(entry: Object, context: String, target: String).returns(T.nilable(String)) }
        def self.provider_name_for_source(entry, context, target)
          return unless entry.is_a?(Array) && entry.length == 2

          name = T.cast(entry[0], String)
          details = object_hash(T.cast(entry[1], Object), "#{context} provider.#{name}")
          source = T.cast(details.fetch("source", nil), T.nilable(String))
          parts = source&.split("/")
          address = if source.nil?
                      "#{DEFAULT_REGISTRY}/#{DEFAULT_NAMESPACE}/#{name}"
                    elsif parts&.length == 2
                      "#{DEFAULT_REGISTRY}/#{source}"
                    else
                      source
                    end
          name if address.downcase == target
        end

        sig { params(value: Object, context: String).returns(T::Array[String]) }
        def self.legacy_provider_block_names(value, context)
          fields = object_hash(value, context)
          default_providers = context.end_with?(".json") ? {} : []
          providers = fields.fetch("provider", default_providers)
          named_providers(providers, context).filter_map do |name, raw_blocks|
            has_version = provider_configurations(raw_blocks, context, name).any? do |block|
              object_hash(block, "#{context} provider.#{name}").key?("version")
            end
            name if has_version
          end
        end

        sig { params(value: Object, context: String).returns(T::Array[[String, Object]]) }
        def self.named_providers(value, context)
          entries = if context.end_with?(".json")
                      object_hash(value, "#{context} provider").to_a
                    else
                      collection_entries(value, "#{context} provider")
                    end
          entries.filter_map do |entry|
            next unless entry.is_a?(Array) && entry.length == 2

            [T.cast(entry[0], String), T.cast(entry[1], Object)]
          end
        end

        sig { params(value: Object, context: String, name: String).returns(T::Array[Object]) }
        def self.provider_configurations(value, context, name)
          if context.end_with?(".json")
            return value.map { |entry| T.cast(entry, Object) } if value.is_a?(Array)

            return [value]
          end
          collection_entries(value, "#{context} provider.#{name}")
        end

        sig { params(value: Object, context: String).returns(T::Hash[String, Object]) }
        def self.object_hash(value, context)
          raise TypeError, "#{context} must be an object" unless value.is_a?(Hash)

          value
        end

        sig { params(value: Object, context: String).returns(T::Array[Object]) }
        def self.collection_entries(value, context)
          case value
          when Array then value.map { |entry| T.cast(entry, Object) }
          when Hash then value.map { |key, entry| [T.cast(key, Object), T.cast(entry, Object)] }
          else raise TypeError, "#{context} must be an array or object"
          end
        end

        sig do
          params(
            root: String,
            boundary: String,
            parser: T.proc.params(filename: String, root: String).returns(T.nilable(Object))
          ).void
        end
        def initialize(root:, boundary:, parser:)
          @root = root
          @boundary = boundary
          @parser = parser
          @visited = T.let([], T::Array[String])
          @parsed_files = T.let({}, T::Hash[String, Object])
        end

        sig { returns(T.nilable(T::Hash[String, Object])) }
        def config_files
          @root = File.realpath(@root)
          @boundary = File.realpath(@boundary)
          return unless inspect_directory(@root)

          @parsed_files
        rescue SystemCallError
          nil
        end

        private

        sig { returns(String) }
        attr_reader :root

        sig { returns(String) }
        attr_reader :boundary

        sig do
          returns(
            T.proc.params(filename: String, root: String).returns(T.nilable(Object))
          )
        end
        attr_reader :parser

        sig { returns(T::Array[String]) }
        attr_reader :visited

        sig { returns(T::Hash[String, Object]) }
        attr_reader :parsed_files

        sig { params(directory: String).returns(T::Boolean) }
        def inspect_directory(directory)
          real_directory = File.realpath(directory)
          return false unless path_within?(real_directory, boundary)
          return true if visited.include?(real_directory)

          visited << real_directory
          files_in_directory(real_directory).all? { |filename| inspect_file(filename, real_directory) }
        rescue SystemCallError
          false
        end

        sig { params(filename: String, directory: String).returns(T::Boolean) }
        def inspect_file(filename, directory)
          return false unless path_within?(File.realpath(filename), boundary)

          parsed = parser.call(filename, boundary)
          return false unless parsed

          parsed_files[filename] = parsed
          sources = module_sources(parsed)
          return false unless sources

          sources.all? { |source| inspect_module_source(source, directory) }
        end

        sig { params(source: String, directory: String).returns(T::Boolean) }
        def inspect_module_source(source, directory)
          return false unless source.start_with?("./", "../")

          child_directory = File.realpath(File.expand_path(source, directory))
          path_within?(child_directory, boundary) && inspect_directory(child_directory)
        rescue SystemCallError
          false
        end

        sig { params(directory: String).returns(T::Array[String]) }
        def files_in_directory(directory)
          config_files = Dir.glob(
            [File.join(directory, "*.tf"), File.join(directory, "*.tf.json")]
          )
          if directory == root
            config_files.reject! { |filename| File.basename(filename) == "zz_dependabot_override.tf" }
          end
          config_files
        end

        sig { params(value: Object).returns(T.nilable(T::Array[String])) }
        def module_sources(value)
          return unless value.is_a?(Hash)

          modules = T.cast(value.fetch("module", {}), Object)
          return [] if modules.nil? || modules == {}
          return unless modules.is_a?(Hash)

          raw_sources = modules.flat_map do |_name, raw_value|
            raw_blocks = T.cast(raw_value, Object)
            blocks = raw_blocks.is_a?(Array) ? raw_blocks : [raw_blocks]
            blocks.map do |entry|
              raw_block = T.cast(entry, Object)
              raw_block.is_a?(Hash) ? T.cast(raw_block["source"], T.nilable(Object)) : nil
            end
          end
          return unless raw_sources.all?(String)

          T.cast(raw_sources, T::Array[String])
        end

        sig { params(path: String, root: String).returns(T::Boolean) }
        def path_within?(path, root)
          path == root || path.start_with?("#{root}#{File::SEPARATOR}")
        end
      end

      # Builds a Terraform CLI config that uses dev_overrides for non-target
      # providers, preventing Terraform from resolving private/custom providers
      # during lockfile updates.
      class ProviderCliConfigBuilder
        extend T::Sig

        DEFAULT_REGISTRY = "registry.terraform.io"
        DEFAULT_NAMESPACE = "hashicorp"

        sig do
          params(
            dependency: Dependabot::Dependency,
            terraform_files: T::Array[Dependabot::DependencyFile],
            checkout_root: T.nilable(String)
          ).void
        end
        def initialize(dependency:, terraform_files:, checkout_root: nil)
          @dependency = dependency
          @terraform_files = terraform_files
          @checkout_root = checkout_root
          @terraform_cli_config_path = T.let(nil, T.nilable(String))
          @dev_override_dir = T.let(nil, T.nilable(String))
        end

        sig { returns(T::Hash[String, String]) }
        def env
          sources = non_target_provider_sources
          return {} if sources.empty?

          config_path = generate_provider_dev_overrides_config(sources)
          { "TF_CLI_CONFIG_FILE" => config_path }
        end

        sig { returns(T.nilable([String, T::Array[String]])) }
        def target_provider_configuration
          target = target_provider_source
          return unless target

          parsed_files = inspect_module_graph
          return unless parsed_files
          return if pinning_unsafe?(parsed_files, target)

          provider_configuration(parsed_files, target)
        end

        sig { void }
        def cleanup
          if @terraform_cli_config_path
            FileUtils.rm_f(@terraform_cli_config_path)
            @terraform_cli_config_path = nil
          end
          return unless @dev_override_dir

          FileUtils.rm_rf(@dev_override_dir)
          @dev_override_dir = nil
        end

        private

        ObjectHash = T.type_alias { T::Hash[String, Object] }
        private_constant :ObjectHash

        sig { returns(Dependabot::Dependency) }
        attr_reader :dependency

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        attr_reader :terraform_files

        sig { returns(T.nilable(T::Hash[String, Object])) }
        def inspect_module_graph
          inspector = FileUpdater::LocalModuleGraphInspector.new(
            root: Dir.pwd,
            boundary: @checkout_root || Dir.pwd,
            parser: ->(filename, root) { parse_module_config(T.cast(filename, String), T.cast(root, String)) }
          )
          parsed_files = inspector.config_files
          return unless parsed_files
          return parsed_files unless parsed_files.empty?

          root = File.realpath(Dir.pwd)
          files = root_terraform_files
          fallback_files = files.each_with_object(T.let({}, T::Hash[String, Object])) do |file, result|
            parsed = parse_dependency_file(file)
            next unless parsed && !LocalModuleGraphInspector.module_calls?(parsed)

            filename = File.expand_path(file.name.delete_prefix("/"), root)
            result[filename] = parsed
          end
          return unless fallback_files.length == files.length

          parsed_files.merge!(fallback_files)
          parsed_files
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def root_terraform_files
          terraform_files.select do |file|
            File.dirname(file.path) == file.directory &&
              file.name.end_with?(".tf", ".tf.json") &&
              File.basename(file.name) != "zz_dependabot_override.tf"
          end
        end

        sig { params(file: Dependabot::DependencyFile).returns(T.nilable(Object)) }
        def parse_dependency_file(file)
          return T.cast(JSON.parse(T.must(file.content)), Object) if file.name.end_with?(".json")

          parse_hcl_file(file)
        rescue JSON::ParserError
          nil
        end

        sig do
          params(parsed_files: T::Hash[String, Object], target: String, selected_version: String).returns(T::Boolean)
        end
        def module_graph_has_exact_constraint?(parsed_files, target, selected_version)
          parsed_files.any? do |filename, parsed|
            module_config_has_exact_constraint?(parsed, filename, target, selected_version)
          end
        end

        sig { params(parsed_files: T::Hash[String, Object]).returns(T::Boolean) }
        def root_module_provider_override?(parsed_files)
          root = File.realpath(Dir.pwd)
          parsed_files.any? do |filename, parsed|
            File.dirname(filename) == root &&
              (LocalModuleGraphInspector.root_override_file?(filename) ||
                LocalModuleGraphInspector.root_json_override_file?(filename)) &&
              override_file_declares_providers?(filename, parsed)
          end
        end

        sig { params(filename: String, parsed: Object).returns(T::Boolean) }
        def override_file_declares_providers?(filename, parsed)
          return LocalModuleGraphInspector.json_value_declares_providers?(parsed) if filename.end_with?(".json")

          terraform_blocks(parsed, filename).any? do |terraform_block|
            object_hash(terraform_block, "#{filename} terraform").key?("required_providers")
          end
        end

        sig { params(parsed_files: T::Hash[String, Object], target: String).returns(T::Boolean) }
        def pinning_unsafe?(parsed_files, target)
          LocalModuleGraphInspector.child_module_has_override_file?(parsed_files, File.realpath(Dir.pwd)) ||
            root_module_provider_override?(parsed_files) ||
            LocalModuleGraphInspector.module_graph_has_legacy_provider_version?(parsed_files, target) ||
            module_graph_has_exact_constraint?(parsed_files, target, T.must(dependency.version))
        end

        sig do
          params(parsed_files: T::Hash[String, Object], target: String).returns(T.nilable([String, T::Array[String]]))
        end
        def provider_configuration(parsed_files, target)
          root = File.realpath(Dir.pwd)
          declarations = parsed_files.flat_map do |filename, parsed|
            next [] unless File.dirname(filename) == root && filename.end_with?(".tf")
            next [] if File.basename(filename) == "zz_dependabot_override.tf"

            provider_declarations(parsed, filename, target)
          end
          local_names = declarations.map(&:first).uniq
          return unless local_names.one?

          local_name = local_names.first
          return unless local_name

          [local_name, declarations.filter_map(&:last).uniq]
        end

        sig { params(filename: String, checkout_root: String).returns(T.nilable(Object)) }
        def parse_module_config(filename, checkout_root)
          contents = File.read(filename)
          return T.cast(JSON.parse(contents), Object) if filename.end_with?(".json")
          return {} if contents.strip.empty?

          relative_path = Pathname.new(filename).relative_path_from(Pathname.new(checkout_root)).to_path
          parse_hcl_file(Dependabot::DependencyFile.new(name: relative_path, content: contents))
        rescue SystemCallError, JSON::ParserError
          nil
        end

        sig do
          params(value: Object, context: String, target: String, selected_version: String).returns(T::Boolean)
        end
        def module_config_has_exact_constraint?(value, context, target, selected_version)
          if context.end_with?(".json")
            json_provider_constraints(value, context, target).any? do |constraint|
              LocalModuleGraphInspector.exact_selected_version_constraint?(constraint, selected_version)
            end
          else
            provider_declarations(value, context, target).any? do |_name, constraint|
              constraint && LocalModuleGraphInspector.exact_selected_version_constraint?(constraint, selected_version)
            end
          end
        rescue ArgumentError, TypeError
          true
        end

        sig { params(value: Object, context: String, target: String).returns(T::Array[String]) }
        def json_provider_constraints(value, context, target)
          fields = object_hash(value, context)
          terraform = fields.fetch("terraform", {})
          blocks = case terraform
                   when Hash then [terraform]
                   when Array then terraform.map { |entry| T.cast(entry, Object) }
                   else raise TypeError, "#{context} terraform must be an object or array"
                   end

          blocks.flat_map do |raw_block|
            block = object_hash(raw_block, "#{context} terraform")
            providers = block.fetch("required_providers", {})
            raise TypeError, "#{context} required_providers must be an object" unless providers.is_a?(Hash)

            object_hash(providers, "#{context} required_providers").filter_map do |name, raw_details|
              details = object_hash(raw_details, "#{context} provider.#{name}")
              source = details["source"]
              normalized_source = normalize_provider_source(
                source.nil? ? nil : string_value(source, "#{context} provider.#{name}.source"),
                name
              )
              next unless normalized_source == target

              constraint = details["version"]
              next if constraint.nil?
              raise TypeError, "#{context} provider.#{name}.version must be a string" unless constraint.is_a?(String)

              constraint
            end
          end
        end

        sig { returns(T::Array[String]) }
        def non_target_provider_sources
          target = target_provider_source
          return [] unless target

          collect_provider_sources_from_files.reject { |s| s == target }
        end

        sig { returns(T.nilable(String)) }
        def target_provider_source
          req = dependency.requirements.first
          return unless req
          return unless req.source_string("type") == "provider"

          hostname = req.source_string("registry_hostname") || DEFAULT_REGISTRY
          identifier = req.source_string("module_identifier")
          return unless identifier

          "#{hostname}/#{identifier}".downcase
        end

        sig { returns(T::Array[String]) }
        def collect_provider_sources_from_files
          terraform_files.flat_map do |file|
            parsed = parse_hcl_file(file)
            provider_sources(parsed.nil? ? {} : parsed, file.path)
          end.uniq
        end

        sig { params(value: Object, context: String).returns(T::Array[String]) }
        def provider_sources(value, context)
          fields = object_hash(value, context)
          blocks = collection_entries(fields.fetch("terraform", []), "#{context} terraform")
          blocks.each_with_index.flat_map do |entry, block_index|
            location = "#{context} terraform[#{block_index}]"
            terraform_block = object_hash(entry, location)
            provider_groups = terraform_block.fetch("required_providers", {})
            groups = collection_entries(provider_groups, "#{location}.required_providers")
            groups.each_with_index.flat_map do |providers, group_index|
              group = "#{location}.required_providers[#{group_index}]"
              collection_entries(providers, group).each_with_index.filter_map do |pair, provider_index|
                provider_source(pair, "#{group} provider[#{provider_index}]")
              end
            end
          end
        end

        sig { params(value: Object, context: String).returns(T.nilable(String)) }
        def provider_source(value, context)
          return unless value.is_a?(Array)

          details = T.cast(value[1], Object)
          return unless details.is_a?(Hash)

          source = T.cast(details.fetch("source", nil), Object)
          address = source.nil? ? nil : string_value(source, "#{context}.source")
          name = string_value(T.cast(value[0], Object), "#{context}.name")
          normalize_provider_source(address, name)
        end

        sig { params(value: Object, context: String, target: String).returns(T::Array[[String, T.nilable(String)]]) }
        def provider_declarations(value, context, target)
          terraform_blocks(value, context).flat_map do |terraform_block|
            location = "#{context} terraform"
            provider_groups = terraform_block.fetch("required_providers", {})
            groups = collection_entries(provider_groups, "#{location}.required_providers")
            groups.each_with_index.flat_map do |providers, group_index|
              group = "#{location}.required_providers[#{group_index}]"
              collection_entries(providers, group).filter_map do |pair|
                next unless pair.is_a?(Array)
                next unless provider_source(pair, group) == target

                details = T.cast(pair[1], Object)
                version = if details.is_a?(Hash) && details.key?("version")
                            string_value(T.cast(details.fetch("version"), Object), "#{group}.version")
                          end
                [string_value(T.cast(pair[0], Object), "#{group}.name"), version]
              end
            end
          end
        end

        sig { params(value: Object, context: String).returns(T::Array[ObjectHash]) }
        def terraform_blocks(value, context)
          fields = object_hash(value, context)
          collection_entries(fields.fetch("terraform", []), "#{context} terraform")
            .each_with_index.map do |entry, index|
            object_hash(entry, "#{context} terraform[#{index}]")
          end
        end

        sig { params(value: Object, context: String).returns(T::Array[Object]) }
        def collection_entries(value, context)
          case value
          when Array
            value.map { |entry| T.cast(entry, Object) }
          when Hash
            value.map { |key, entry| [T.cast(key, Object), T.cast(entry, Object)] }
          else
            raise TypeError, "#{context} must be an array or object"
          end
        end

        sig { params(value: Object, context: String).returns(ObjectHash) }
        def object_hash(value, context)
          raise TypeError, "#{context} must be an object" unless value.is_a?(Hash)

          value.to_h do |raw_key, raw_value|
            key = T.cast(raw_key, Object)
            raise TypeError, "#{context} keys must be strings" unless key.is_a?(String)

            [key, T.cast(raw_value, Object)]
          end
        end

        sig { params(value: Object, context: String).returns(String) }
        def string_value(value, context)
          return value if value.is_a?(String)

          raise TypeError, "#{context} must be a string"
        end

        sig { params(source_address: T.nilable(String), name: String).returns(String) }
        def normalize_provider_source(source_address, name)
          if source_address
            parts = source_address.split("/")
            if parts.length == 2
              "#{DEFAULT_REGISTRY}/#{source_address}".downcase
            else
              source_address.downcase
            end
          else
            "#{DEFAULT_REGISTRY}/#{DEFAULT_NAMESPACE}/#{name}".downcase
          end
        end

        sig { params(file: Dependabot::DependencyFile).returns(T.nilable(Object)) }
        def parse_hcl_file(file)
          return {} unless file.content

          SharedHelpers.in_a_temporary_directory do
            File.write("tmp.tf", file.content)
            command = "#{terraform_hcl2_parser_path} < tmp.tf"
            stdout, _stderr, process = Open3.capture3(command)
            return unless process.success?

            T.cast(JSON.parse(stdout), Object)
          end
        rescue StandardError
          nil
        end

        sig { params(provider_sources: T::Array[String]).returns(String) }
        def generate_provider_dev_overrides_config(provider_sources)
          dev_override_dir = File.join(Dir.tmpdir, "dependabot-tf-dev-#{SecureRandom.hex(4)}")
          FileUtils.mkdir_p(dev_override_dir)
          @dev_override_dir = dev_override_dir

          overrides = provider_sources.map do |source|
            "    \"#{source}\" = \"#{dev_override_dir}\""
          end.join("\n")

          config_content = <<~CONFIG
            provider_installation {
              dev_overrides {
            #{overrides}
              }
              direct {}
            }
          CONFIG

          config_path = File.join(Dir.tmpdir, "dependabot-terraform-#{SecureRandom.hex(4)}.rc")
          File.write(config_path, config_content)
          @terraform_cli_config_path = config_path

          config_path
        end

        sig { returns(String) }
        def terraform_hcl2_parser_path
          helper_bin_dir = File.join(native_helpers_root, "terraform/bin")
          Pathname.new(File.join(helper_bin_dir, "hcl2json")).cleanpath.to_path
        end

        sig { returns(String) }
        def native_helpers_root
          default_path = File.join(__dir__, "../../../../helpers/install-dir")
          ENV.fetch("DEPENDABOT_NATIVE_HELPERS_PATH", default_path)
        end
      end
    end
  end
end
