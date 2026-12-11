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

        sig { params(constraint: String, selected_version: String).returns(T::Boolean) }
        def self.exact_selected_version_constraint?(constraint, selected_version)
          exact_version = Terraform::Version.new(selected_version)
          constraint.split(",").any? do |part|
            Terraform::Requirement.parse(part.strip) == ["=", exact_version]
          end
        end

        sig { params(contents: T.nilable(String)).returns(T::Boolean) }
        def self.json_override_declares_providers?(contents)
          return true unless contents

          parsed = T.cast(JSON.parse(contents), Object)
          return true unless parsed.is_a?(Hash)

          contains_required_providers?(T.cast(parsed.fetch("terraform", nil), Object))
        rescue JSON::ParserError
          true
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

        sig do
          params(
            root: String,
            parser: T.proc.params(filename: String, root: String).returns(T.nilable(Object))
          ).void
        end
        def initialize(root:, parser:)
          @root = root
          @parser = parser
          @visited = T.let([], T::Array[String])
          @files = T.let([], T::Array[String])
        end

        sig { returns(T.nilable(T::Array[String])) }
        def config_files
          @root = File.realpath(@root)
          return unless inspect_directory(@root)

          @files
        rescue SystemCallError
          nil
        end

        private

        sig { returns(String) }
        attr_reader :root

        sig do
          returns(
            T.proc.params(filename: String, root: String).returns(T.nilable(Object))
          )
        end
        attr_reader :parser

        sig { returns(T::Array[String]) }
        attr_reader :visited

        sig { returns(T::Array[String]) }
        attr_reader :files

        sig { params(directory: String).returns(T::Boolean) }
        def inspect_directory(directory)
          real_directory = File.realpath(directory)
          return false unless path_within?(real_directory, root)
          return true if visited.include?(real_directory)

          visited << real_directory
          files_in_directory(real_directory).all? { |filename| inspect_file(filename, real_directory) }
        rescue SystemCallError
          false
        end

        sig { params(filename: String, directory: String).returns(T::Boolean) }
        def inspect_file(filename, directory)
          return false unless path_within?(File.realpath(filename), root)

          parsed = parser.call(filename, root)
          return false unless parsed

          sources = module_sources(parsed)
          return false unless sources

          sources.all? { |source| inspect_module_source(source, directory) }
        end

        sig { params(source: String, directory: String).returns(T::Boolean) }
        def inspect_module_source(source, directory)
          return false unless source.start_with?("./", "../")

          child_directory = File.realpath(File.expand_path(source, directory))
          path_within?(child_directory, root) && inspect_directory(child_directory)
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
          files.concat(config_files)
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
            terraform_files: T::Array[Dependabot::DependencyFile]
          ).void
        end
        def initialize(dependency:, terraform_files:)
          @dependency = dependency
          @terraform_files = terraform_files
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
          return if root_module_provider_override?
          return if module_graph_requires_normal_resolution?(target, T.must(dependency.version))

          declarations = root_module_terraform_files.flat_map do |file|
            provider_declarations(parse_hcl_file(file), file.path, target)
          end
          local_names = declarations.map(&:first).uniq

          return unless local_names.one?

          local_name = local_names.first
          return unless local_name

          [local_name, declarations.filter_map(&:last).uniq]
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

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def root_module_terraform_files
          terraform_files.select do |file|
            File.dirname(file.path) == file.directory &&
              file.name.end_with?(".tf") &&
              !generated_override_file?(file.name)
          end
        end

        sig { params(filename: String).returns(T::Boolean) }
        def generated_override_file?(filename)
          File.basename(filename) == "zz_dependabot_override.tf"
        end

        sig { returns(T::Boolean) }
        def root_module_provider_override?
          root_module_terraform_files.any? do |file|
            next false unless root_override_file?(file.name)

            hcl_override_declares_providers?(file)
          end ||
            root_module_json_override_files.any? do |file|
              json_override_declares_providers?(file.content)
            end ||
            disk_root_override_files.any? { |filename| disk_override_declares_providers?(filename) }
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def root_module_json_override_files
          terraform_files.select do |file|
            File.dirname(file.path) == file.directory &&
              file.name.match?(%r{(?:\A|/)(?:[^/]*_)?override\.tf\.json\z}) &&
              !generated_override_file?(file.name)
          end
        end

        sig { params(filename: String).returns(T::Boolean) }
        def root_override_file?(filename)
          filename.match?(%r{(?:\A|/)(?:[^/]*_)?override\.tf\z})
        end

        sig { returns(T::Array[String]) }
        def disk_root_override_files
          Dir.glob(["*override.tf", "*override.tf.json"]).select do |filename|
            filename.match?(/\A(?:.*_)?override\.tf(?:\.json)?\z/) && !generated_override_file?(filename)
          end
        end

        sig { params(filename: String).returns(T::Boolean) }
        def disk_override_declares_providers?(filename)
          contents = File.read(filename)
          if filename.end_with?(".json")
            json_override_declares_providers?(contents)
          else
            file = Dependabot::DependencyFile.new(name: filename, content: contents)
            hcl_override_declares_providers?(file)
          end
        rescue SystemCallError
          true
        end

        sig { params(file: Dependabot::DependencyFile).returns(T::Boolean) }
        def hcl_override_declares_providers?(file)
          parsed = parse_hcl_file(file)
          content = file.content
          return true if content && !content.empty? && parsed == {}

          terraform_blocks(parsed, file.path).any? do |terraform_block|
            object_hash(terraform_block, "#{file.path} terraform").key?("required_providers")
          end
        end

        sig { params(contents: T.nilable(String)).returns(T::Boolean) }
        def json_override_declares_providers?(contents)
          LocalModuleGraphInspector.json_override_declares_providers?(contents)
        end

        sig { params(target: String, selected_version: String).returns(T::Boolean) }
        def module_graph_requires_normal_resolution?(target, selected_version)
          inspector = FileUpdater::LocalModuleGraphInspector.new(
            root: Dir.pwd,
            parser: ->(filename, root) { parse_module_config(T.cast(filename, String), T.cast(root, String)) }
          )
          config_files = inspector.config_files
          return true unless config_files

          config_files.any? do |filename|
            parsed = parse_module_config(filename, File.realpath(Dir.pwd))
            !parsed || module_config_has_exact_constraint?(parsed, filename, target, selected_version)
          end
        end

        sig { params(filename: String, checkout_root: String).returns(T.nilable(Object)) }
        def parse_module_config(filename, checkout_root)
          contents = File.read(filename)
          return T.cast(JSON.parse(contents), Object) if filename.end_with?(".json")
          return {} if contents.strip.empty?

          relative_path = Pathname.new(filename).relative_path_from(Pathname.new(checkout_root)).to_path
          parsed = parse_hcl_file(Dependabot::DependencyFile.new(name: relative_path, content: contents))
          parsed unless parsed == {}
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
            provider_sources(parse_hcl_file(file), file.path)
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

        sig { params(file: Dependabot::DependencyFile).returns(Object) }
        def parse_hcl_file(file)
          return {} unless file.content

          SharedHelpers.in_a_temporary_directory do
            File.write("tmp.tf", file.content)
            command = "#{terraform_hcl2_parser_path} < tmp.tf"
            stdout, _stderr, process = Open3.capture3(command)
            return {} unless process.success?

            T.cast(JSON.parse(stdout), Object)
          end
        rescue StandardError
          {}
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
