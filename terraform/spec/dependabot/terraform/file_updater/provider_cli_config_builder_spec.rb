# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "json"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/terraform/file_updater/provider_cli_config_builder"

RSpec.describe Dependabot::Terraform::FileUpdater::ProviderCliConfigBuilder do
  extend T::Sig

  # Builds a JSON string matching the hcl2json output format for a
  # terraform required_providers block.
  sig { params(providers: T::Hash[String, Object]).returns(String) }
  def providers_json(providers)
    JSON.generate(
      "terraform" => [{ "required_providers" => [providers] }]
    )
  end

  sig { returns(Dependabot::Terraform::FileUpdater::ProviderCliConfigBuilder) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:builder) do
    described_class.new(
      dependency: dependency,
      terraform_files: terraform_files
    )
  end

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(Dependabot::Dependency) }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: "hashicorp/aws",
      version: "3.42.0",
      previous_version: "3.37.0",
      requirements: [{
        requirement: "3.42.0",
        groups: [],
        file: "versions.tf",
        source: source
      }],
      previous_requirements: [{
        requirement: "3.37.0",
        groups: [],
        file: "versions.tf",
        source: source
      }],
      package_manager: "terraform"
    )
  end

  sig { returns(Dependabot::DependencyRequirement::Source) }
  let(:source) do
    {
      type: "provider",
      registry_hostname: "registry.terraform.io",
      module_identifier: "hashicorp/aws"
    }
  end

  sig { returns(T::Array[Dependabot::DependencyFile]) }
  let(:terraform_files) { [] }
  # rubocop:enable RSpec/ScatteredLet

  # Stub the hcl2json binary — the external boundary. parse_hcl_file writes
  # file.content to tmp.tf then runs hcl2json, so we set file content to
  # the desired JSON and echo it back via the stub.
  before do
    allow(Open3).to receive(:capture3).and_wrap_original do |original, *args|
      if args.first&.include?("hcl2json")
        content = File.exist?("tmp.tf") ? File.read("tmp.tf") : "{}"
        [content, "", instance_double(Process::Status, success?: true)]
      else
        original.call(*args)
      end
    end
  end

  describe "#env" do
    context "with legacy collection shapes" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) do
        [
          Dependabot::DependencyFile.new(name: "empty.tf", content: '{"terraform":{}}'),
          Dependabot::DependencyFile.new(
            name: "empty-providers.tf", content: '{"terraform":[{"required_providers":{}}]}'
          ),
          Dependabot::DependencyFile.new(
            name: "direct-map.tf",
            content: '{"terraform":[{"required_providers":{"ignored":{"source":["not-consumed"]}}}]}'
          ),
          Dependabot::DependencyFile.new(
            name: "pairs.tf", content: '{"terraform":[{"required_providers":[[["random",{}]]]}]}'
          )
        ]
      end

      after { builder.cleanup }

      it "keeps empty and direct-map skips while retaining array-pair iteration" do
        config_content = File.read(builder.env.fetch("TF_CLI_CONFIG_FILE"))

        expect(config_content).to include("registry.terraform.io/hashicorp/random")
        expect(config_content).not_to include("ignored")
      end
    end

    context "with a malformed consumed provider source" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) do
        [
          Dependabot::DependencyFile.new(
            name: "nested/providers.tf",
            content: providers_json(
              "random" => {},
              "private" => { "source" => ["sentinel-source-value"] }
            )
          )
        ]
      end

      it "reports the consumed source with file and field context" do
        expect { builder.env }.to raise_error(
          TypeError, %r{nested/providers\.tf.*terraform\[0\].required_providers\[0\].*provider\[1\].source.*string}
        ) do |error|
          expect(error.message).not_to include("sentinel-source-value")
        end
      end
    end

    context "with best-effort helper failures before a valid file" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) do
        [
          Dependabot::DependencyFile.new(name: "missing.tf", content: nil),
          Dependabot::DependencyFile.new(name: "invalid-json.tf", content: "{"),
          Dependabot::DependencyFile.new(name: "failed-process.tf", content: "failed-process"),
          Dependabot::DependencyFile.new(name: "capture-error.tf", content: "capture-error"),
          Dependabot::DependencyFile.new(name: "valid.tf", content: providers_json("random" => {}))
        ]
      end

      before do
        allow(Open3).to receive(:capture3).and_wrap_original do |original, *args|
          if args.first&.include?("hcl2json")
            content = File.read("tmp.tf")
            raise IOError, "helper capture failed" if content == "capture-error"

            [content, "", instance_double(Process::Status, success?: content != "failed-process")]
          else
            original.call(*args)
          end
        end
      end

      after { builder.cleanup }

      it "keeps helper failures empty while collecting another valid file" do
        config_content = File.read(builder.env.fetch("TF_CLI_CONFIG_FILE"))

        expect(config_content).to include("registry.terraform.io/hashicorp/random")
        expect(Open3).to have_received(:capture3).with(a_string_matching(/hcl2json/)).exactly(4).times
      end
    end

    context "with a successful non-object helper response" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) { [Dependabot::DependencyFile.new(name: "bad-shape.tf", content: "false")] }

      it "leaves consumed-shape errors outside the helper fallback" do
        expect { builder.env }.to raise_error(TypeError, /bad-shape\.tf must be an object/)
      end
    end

    context "with explicit empty and null source strings" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) do
        [
          Dependabot::DependencyFile.new(
            name: "sources.tf",
            content: providers_json(
              "empty" => { "source" => "" },
              "random" => { "source" => nil },
              "ignored" => ["unused-details"]
            )
          )
        ]
      end

      after { builder.cleanup }

      it "preserves the empty address and only defaults the null address" do
        config_content = File.read(builder.env.fetch("TF_CLI_CONFIG_FILE"))

        expect(config_content).to include('"" = "', "registry.terraform.io/hashicorp/random")
        expect(config_content).not_to include("ignored")
      end
    end

    context "when the dependency is a git source (not a provider)" do
      sig { returns(Dependabot::Dependency) }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "origin_label",
          version: "0.4.1",
          previous_version: "0.3.7",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "main.tf",
            source: {
              type: "git",
              url: "https://github.com/cloudposse/terraform-null-label.git",
              ref: "tags/0.4.1"
            }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "main.tf",
            source: {
              type: "git",
              url: "https://github.com/cloudposse/terraform-null-label.git",
              ref: "tags/0.3.7"
            }
          }],
          package_manager: "terraform"
        )
      end

      it "returns an empty hash" do
        expect(builder.env).to eq({})
      end
    end

    context "when no terraform files are provided" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) { [] }

      it "returns an empty hash" do
        expect(builder.env).to eq({})
      end
    end

    context "when the only provider in the file is the target provider" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) do
        [
          Dependabot::DependencyFile.new(
            name: "versions.tf",
            content: providers_json(
              "aws" => { "source" => "hashicorp/aws", "version" => ">= 3.37.0" }
            )
          )
        ]
      end

      it "returns an empty hash" do
        expect(builder.env).to eq({})
      end
    end

    context "when there are non-target providers" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) do
        [
          Dependabot::DependencyFile.new(
            name: "versions.tf",
            content: providers_json(
              "aws" => { "source" => "hashicorp/aws", "version" => ">= 3.37.0" },
              "nonexistent" => { "source" => "acme-corp/nonexistent", "version" => ">= 0.1" }
            )
          )
        ]
      end

      after { builder.cleanup }

      it "returns a TF_CLI_CONFIG_FILE env var" do
        result = builder.env
        expect(result).to have_key("TF_CLI_CONFIG_FILE")
        expect(File.exist?(result["TF_CLI_CONFIG_FILE"])).to be true
      end

      it "generates config with dev_overrides for the non-target provider only" do
        config_path = builder.env.fetch("TF_CLI_CONFIG_FILE")
        config_content = File.read(config_path)

        expect(config_content).to include("registry.terraform.io/acme-corp/nonexistent")
        expect(config_content).not_to include("hashicorp/aws")
      end

      it "generates valid terraform CLI config structure" do
        config_path = builder.env.fetch("TF_CLI_CONFIG_FILE")
        config_content = File.read(config_path)

        expect(config_content).to include("provider_installation {")
        expect(config_content).to include("dev_overrides {")
        expect(config_content).to include("direct {}")
      end

      context "when the target requirement source uses string keys" do
        sig { returns(Dependabot::DependencyRequirement::Source) }
        let(:source) do
          {
            "type" => "provider",
            "registry_hostname" => "registry.terraform.io",
            "module_identifier" => "hashicorp/aws"
          }
        end

        it "still excludes the target provider" do
          config_content = File.read(builder.env.fetch("TF_CLI_CONFIG_FILE"))

          expect(config_content).to include("registry.terraform.io/acme-corp/nonexistent")
          expect(config_content).not_to include("hashicorp/aws")
        end
      end
    end

    context "when providers span multiple files" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) do
        [
          Dependabot::DependencyFile.new(
            name: "versions.tf",
            content: providers_json(
              "aws" => { "source" => "hashicorp/aws", "version" => ">= 3.37.0" }
            )
          ),
          Dependabot::DependencyFile.new(
            name: "modules/providers.tf",
            content: providers_json(
              "azurerm" => { "source" => "hashicorp/azurerm", "version" => ">= 2.48.0" }
            )
          )
        ]
      end

      after { builder.cleanup }

      it "collects providers from all files" do
        config_path = builder.env.fetch("TF_CLI_CONFIG_FILE")
        config_content = File.read(config_path)

        expect(config_content).to include("registry.terraform.io/hashicorp/azurerm")
        expect(config_content).not_to include("hashicorp/aws")
      end
    end

    context "with a provider using a two-part source address" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) do
        [
          Dependabot::DependencyFile.new(
            name: "versions.tf",
            content: providers_json(
              "aws" => { "source" => "hashicorp/aws", "version" => ">= 3.0" },
              "datadog" => { "source" => "DataDog/datadog", "version" => ">= 3.0" }
            )
          )
        ]
      end

      after { builder.cleanup }

      it "prepends the default registry hostname" do
        config_content = File.read(builder.env.fetch("TF_CLI_CONFIG_FILE"))

        expect(config_content).to include("registry.terraform.io/datadog/datadog")
      end
    end

    context "with a provider using a three-part source address (custom registry)" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) do
        [
          Dependabot::DependencyFile.new(
            name: "versions.tf",
            content: providers_json(
              "aws" => { "source" => "hashicorp/aws", "version" => ">= 3.0" },
              "custom" => { "source" => "custom.registry.io/org/custom", "version" => ">= 1.0" }
            )
          )
        ]
      end

      after { builder.cleanup }

      it "uses the source address as-is" do
        config_content = File.read(builder.env.fetch("TF_CLI_CONFIG_FILE"))

        expect(config_content).to include("custom.registry.io/org/custom")
      end
    end

    context "with a provider that has no explicit source" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) do
        [
          Dependabot::DependencyFile.new(
            name: "versions.tf",
            content: providers_json(
              "aws" => { "source" => "hashicorp/aws", "version" => ">= 3.0" },
              "random" => { "version" => ">= 3.0" }
            )
          )
        ]
      end

      after { builder.cleanup }

      it "defaults to registry.terraform.io/hashicorp/<name>" do
        config_content = File.read(builder.env.fetch("TF_CLI_CONFIG_FILE"))

        expect(config_content).to include("registry.terraform.io/hashicorp/random")
      end
    end

    context "with mixed-case provider source addresses" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) do
        [
          Dependabot::DependencyFile.new(
            name: "versions.tf",
            content: providers_json(
              "aws" => { "source" => "hashicorp/aws", "version" => ">= 3.0" },
              "dd" => { "source" => "DataDog/Datadog", "version" => ">= 3.0" }
            )
          )
        ]
      end

      after { builder.cleanup }

      it "normalizes source addresses to lowercase" do
        config_content = File.read(builder.env.fetch("TF_CLI_CONFIG_FILE"))

        expect(config_content).to include("registry.terraform.io/datadog/datadog")
        expect(config_content).not_to include("DataDog")
      end
    end

    context "when the same provider appears in multiple files" do
      # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
      sig { returns(String) }
      let(:provider_json) do
        providers_json(
          "aws" => { "source" => "hashicorp/aws", "version" => ">= 3.0" },
          "random" => { "source" => "hashicorp/random", "version" => ">= 3.0" }
        )
      end

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) do
        [
          Dependabot::DependencyFile.new(name: "a.tf", content: provider_json),
          Dependabot::DependencyFile.new(name: "b.tf", content: provider_json)
        ]
      end
      # rubocop:enable RSpec/ScatteredLet

      after { builder.cleanup }

      it "deduplicates provider sources" do
        config_content = File.read(builder.env.fetch("TF_CLI_CONFIG_FILE"))

        occurrences = config_content.scan("registry.terraform.io/hashicorp/random").length
        expect(occurrences).to eq(1)
      end
    end

    context "when a provider entry is a string rather than a hash" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) do
        [
          Dependabot::DependencyFile.new(
            name: "versions.tf",
            content: providers_json(
              "aws" => { "source" => "hashicorp/aws", "version" => ">= 3.0" },
              "random" => "hashicorp/random"
            )
          )
        ]
      end

      it "skips non-hash provider entries without error" do
        expect { builder.env }.not_to raise_error
      end
    end

    context "when the hcl2json parser returns empty output" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) do
        [Dependabot::DependencyFile.new(name: "bad.tf", content: "{}")]
      end

      it "returns an empty hash" do
        expect(builder.env).to eq({})
      end
    end
  end

  describe "#target_provider_configuration" do
    sig { returns(T::Array[Dependabot::DependencyFile]) }
    let(:terraform_files) do
      [
        Dependabot::DependencyFile.new(
          name: "versions.tf",
          content: providers_json(
            "aws" => { "source" => "hashicorp/aws", "version" => ">= 3.0" }
          )
        ),
        Dependabot::DependencyFile.new(
          name: "zz_dependabot_override.tf",
          content: providers_json(
            "aws-alias" => { "source" => "hashicorp/aws", "version" => "= 3.42.0" }
          )
        )
      ]
    end

    it "ignores the generated override when resolving root provider names and constraints" do
      expect(builder.target_provider_configuration).to eq(["aws", [">= 3.0"]])
    end

    context "when fallback dependency files contain an untraversable module call" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) do
        [
          Dependabot::DependencyFile.new(
            name: "versions.tf",
            content: providers_json(
              "aws" => { "source" => "hashicorp/aws", "version" => "~> 3.0" }
            )
          ),
          Dependabot::DependencyFile.new(
            name: "main.tf",
            content: JSON.generate("module" => { "child" => { "source" => "./modules/child" } })
          )
        ]
      end

      it "does not resolve a pin when the module files are not on disk" do
        Dir.mktmpdir do |root|
          Dir.chdir(root) do
            expect(builder.target_provider_configuration).to be_nil
          end
        end
      end
    end

    context "when a child override's provider source is declared in another file" do
      it "does not resolve a pin" do
        Dir.mktmpdir do |root|
          child = File.join(root, "modules/child")
          FileUtils.mkdir_p(child)
          File.write(
            File.join(root, "main.tf"),
            '{"module":{"child":{"source":"./modules/child"}}}'
          )
          File.write(
            File.join(root, "versions.tf"),
            providers_json(
              "aws" => { "source" => "hashicorp/aws", "version" => "~> 3.0" }
            )
          )
          File.write(
            File.join(child, "versions.tf"),
            providers_json("cloud" => { "source" => "hashicorp/aws" })
          )
          File.write(
            File.join(child, "a_override.tf"),
            providers_json("cloud" => { "version" => "= 3.42.0" })
          )

          Dir.chdir(root) do
            expect(builder.target_provider_configuration).to be_nil
          end
        end
      end
    end

    context "when a child module symlink resolves outside the checkout" do
      it "does not resolve a pin or read the outside module config" do
        Dir.mktmpdir do |parent|
          checkout = File.join(parent, "repo")
          root = File.join(checkout, "envs/prod")
          outside = File.join(parent, "outside")
          FileUtils.mkdir_p([File.join(root, "modules"), outside])
          link = File.join(root, "modules/child")
          File.symlink(outside, link)
          outside_config = File.join(outside, "versions.tf")
          File.write(outside_config, providers_json("aws" => { "version" => "= 3.42.0" }))
          File.write(
            File.join(root, "main.tf"),
            '{"module":{"child":{"source":"./modules/child"}}}'
          )
          File.write(
            File.join(root, "versions.tf"),
            providers_json(
              "aws" => { "source" => "hashicorp/aws", "version" => "~> 3.0" }
            )
          )
          allow(File).to receive(:read).and_call_original

          Dir.chdir(root) do
            expect(File).not_to receive(:read).with(outside_config)
            expect(File).not_to receive(:read).with(File.join(link, "versions.tf"))
            scoped_builder = described_class.new(
              dependency: dependency, terraform_files: terraform_files, checkout_root: checkout
            )
            expect(scoped_builder.target_provider_configuration).to be_nil
          end
        end
      end
    end

    context "when a child module source escapes the checkout" do
      it "does not resolve a pin or read the outside module config" do
        Dir.mktmpdir do |parent|
          checkout = File.join(parent, "repo")
          root = File.join(checkout, "envs/prod")
          outside = File.join(parent, "outside")
          FileUtils.mkdir_p([root, outside])
          outside_config = File.join(outside, "versions.tf")
          File.write(outside_config, providers_json("aws" => { "version" => "= 3.42.0" }))
          source = Pathname.new(outside).relative_path_from(Pathname.new(root)).to_path
          File.write(
            File.join(root, "main.tf"),
            JSON.generate("module" => { "child" => { "source" => source } })
          )
          File.write(
            File.join(root, "versions.tf"),
            providers_json(
              "aws" => { "source" => "hashicorp/aws", "version" => "~> 3.0" }
            )
          )
          allow(File).to receive(:read).and_call_original

          Dir.chdir(root) do
            expect(File).not_to receive(:read).with(outside_config)
            scoped_builder = described_class.new(
              dependency: dependency, terraform_files: terraform_files, checkout_root: checkout
            )
            expect(scoped_builder.target_provider_configuration).to be_nil
          end
        end
      end
    end

    context "with fetched provider overrides with an empty prefix" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) do
        super() + [
          Dependabot::DependencyFile.new(
            name: override_name,
            content: providers_json("aws" => { "source" => "hashicorp/aws" })
          )
        ]
      end

      context "with an HCL override" do
        sig { returns(String) }
        let(:override_name) { "_override.tf" }

        it "does not resolve a pin" do
          expect(builder.target_provider_configuration).to be_nil
        end
      end

      context "with a JSON override" do
        sig { returns(String) }
        let(:override_name) { "_override.tf.json" }

        it "does not resolve a pin" do
          expect(builder.target_provider_configuration).to be_nil
        end
      end
    end

    context "with a JSON override declaring required providers" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) do
        [
          Dependabot::DependencyFile.new(
            name: "versions.tf",
            content: providers_json(
              "aws" => { "source" => "hashicorp/aws", "version" => ">= 3.0" }
            )
          ),
          Dependabot::DependencyFile.new(
            name: "z_override.tf.json",
            content: '{"terraform":{"required_providers":{"aws":{"source":"hashicorp/random"},' \
                     '"aws-alt":{"source":"hashicorp/aws"}}}}'
          )
        ]
      end

      it "does not resolve a pin through the overridden provider names" do
        expect(builder.target_provider_configuration).to be_nil
      end

      context "when the terraform block is an array" do
        sig { returns(T::Array[Dependabot::DependencyFile]) }
        let(:terraform_files) do
          super().tap do |files|
            T.must(files.last).content = '{"terraform":[{"required_providers":{"aws":{}}}]}'
          end
        end

        it "does not resolve a pin" do
          expect(builder.target_provider_configuration).to be_nil
        end
      end

      context "when the JSON cannot be parsed" do
        sig { returns(T::Array[Dependabot::DependencyFile]) }
        let(:terraform_files) do
          super().tap { |files| T.must(files.last).content = '{"terraform":' }
        end

        it "does not resolve a pin" do
          expect(builder.target_provider_configuration).to be_nil
        end
      end

      context "when the override has no provider declarations" do
        sig { returns(T::Array[Dependabot::DependencyFile]) }
        let(:terraform_files) do
          super().tap { |files| T.must(files.last).content = '{"terraform":{"required_version":">= 1.0"}}' }
        end

        it "keeps the pin available" do
          expect(builder.target_provider_configuration).to eq(["aws", [">= 3.0"]])
        end
      end
    end
  end

  describe "#cleanup" do
    context "when env has not been called" do
      it "does not raise" do
        expect { builder.cleanup }.not_to raise_error
      end
    end

    context "when env has been called and created temp files" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:terraform_files) do
        [
          Dependabot::DependencyFile.new(
            name: "versions.tf",
            content: providers_json(
              "aws" => { "source" => "hashicorp/aws", "version" => ">= 3.0" },
              "private" => { "source" => "acme/private", "version" => ">= 1.0" }
            )
          )
        ]
      end

      it "removes the config file and dev_override directory" do
        config_path = builder.env.fetch("TF_CLI_CONFIG_FILE")

        config_content = File.read(config_path)
        match = T.must(config_content.match(/"([^"]*dependabot-tf-dev[^"]*)"/))
        dev_dir = T.must(match[1])

        expect(File.exist?(config_path)).to be true
        expect(Dir.exist?(dev_dir)).to be true

        builder.cleanup

        expect(File.exist?(config_path)).to be false
        expect(Dir.exist?(dev_dir)).to be false
      end

      it "is safe to call multiple times" do
        builder.env

        builder.cleanup
        expect { builder.cleanup }.not_to raise_error
      end
    end
  end
end
