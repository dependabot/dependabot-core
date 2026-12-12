# typed: false
# frozen_string_literal: true

# Sorbet cannot resolve the error_message fixture defined only in child contexts.

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/terraform/file_fetcher"
require "dependabot/terraform/file_parser"
require "dependabot/terraform/file_updater"
require_common_spec "file_updaters/shared_examples_for_file_updaters"

RSpec.describe Dependabot::Terraform::FileUpdater do
  subject(:updater) do
    described_class.new(
      dependency_files: files,
      dependencies: dependencies,
      credentials: credentials,
      repo_contents_path: repo_contents_path
    )
  end

  let(:credentials) do
    [{ "type" => "git_source", "host" => "github.com", "username" => "x-access-token", "password" => "token" }]
  end
  let(:dependencies) { [] }
  let(:files) { project_dependency_files(project_name) }
  let(:repo_contents_path) { build_tmp_repo(project_name) }
  let(:project_name) { "" }

  it_behaves_like "a dependency file updater"

  describe "#updated_dependency_files" do
    subject(:updated_dependency_files) { updater.updated_dependency_files }

    context "with a private module" do
      let(:project_name) { "private_module" }

      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "example-org-5d3190/s3-webapp/aws",
            version: "1.0.1",
            previous_version: "1.0.0",
            requirements: [{
              requirement: "1.0.1",
              groups: [],
              file: "main.tf",
              source: {
                type: "registry",
                registry_hostname: "app.terraform.io",
                module_identifier: "example-org-5d3190/s3-webapp/aws"
              }
            }],
            previous_requirements: [{
              requirement: "1.0.0",
              groups: [],
              file: "main.tf",
              source: {
                type: "registry",
                registry_hostname: "app.terraform.io",
                module_identifier: "example-org-5d3190/s3-webapp/aws"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates the private module version" do
        updated_file = updated_dependency_files.find { |file| file.name == "main.tf" }

        expect(updated_file.content).to include(<<~HCL)
          module "s3-webapp" {
            source  = "app.terraform.io/example-org-5d3190/s3-webapp/aws"
            version = "1.0.1"
          }
        HCL
      end
    end

    context "with a private module with v-prefix" do
      let(:project_name) { "private_module_with_v_prefix" }

      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "example-org-5d3190/s3-webapp/aws",
            version: "2.0.0",
            previous_version: "v1.0.0",
            requirements: [{
              requirement: "2.0.0",
              groups: [],
              file: "main.tf",
              source: {
                type: "registry",
                registry_hostname: "app.terraform.io",
                module_identifier: "example-org-5d3190/s3-webapp/aws"
              }
            }],
            previous_requirements: [{
              requirement: "v1.0.0",
              groups: [],
              file: "main.tf",
              source: {
                type: "registry",
                registry_hostname: "app.terraform.io",
                module_identifier: "example-org-5d3190/s3-webapp/aws"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates the private module version and drops the v-prefix" do
        updated_file = updated_dependency_files.find { |file| file.name == "main.tf" }

        expect(updated_file.content).to include(<<~HCL)
          module "s3-webapp" {
            source  = "app.terraform.io/example-org-5d3190/s3-webapp/aws"
            version = "2.0.0"
          }
        HCL
      end
    end

    context "with private modules with different versions" do
      let(:project_name) { "private_modules_with_different_versions" }

      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "example-org-5d3190/s3-webapp/aws",
            version: "0.11.0",
            previous_version: "0.9.1",
            requirements: [{
              requirement: "0.11.0",
              groups: [],
              file: "main.tf",
              source: {
                type: "registry",
                registry_hostname: "app.terraform.io",
                module_identifier: "example-org-5d3190/s3-webapp/aws"
              }
            }, {
              requirement: "0.11.0",
              groups: [],
              file: "main.tf",
              source: {
                type: "registry",
                registry_hostname: "app.terraform.io",
                module_identifier: "example-org-5d3190/s3-webapp/aws"
              }
            }],
            previous_requirements: [{
              requirement: "0.9.1",
              groups: [],
              file: "main.tf",
              source: {
                type: "registry",
                registry_hostname: "app.terraform.io",
                module_identifier: "example-org-5d3190/s3-webapp/aws"
              }
            }, {
              requirement: "0.11.0",
              groups: [],
              file: "main.tf",
              source: {
                type: "registry",
                registry_hostname: "app.terraform.io",
                module_identifier: "example-org-5d3190/s3-webapp/aws"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates all private modules versions" do
        updated_file = updated_dependency_files.find { |file| file.name == "main.tf" }

        expect(updated_file.content).to include(<<~HCL)
          module "s3-webapp-first" {
            source  = "app.terraform.io/example-org-5d3190/s3-webapp/aws"
            version = "0.11.0"
          }

          module "s3-webapp-second" {
            source  = "app.terraform.io/example-org-5d3190/s3-webapp/aws"
            version = "0.11.0"
          }
        HCL
      end
    end

    context "with a private provider" do
      let(:project_name) { "private_provider" }

      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "namespace/name",
            version: "1.0.1",
            previous_version: "1.0.0",
            requirements: [{
              requirement: "1.0.1",
              groups: [],
              file: "main.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.example.org",
                module_identifier: "namespace/name"
              }
            }],
            previous_requirements: [{
              requirement: "1.0.0",
              groups: [],
              file: "main.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.example.org",
                module_identifier: "namespaces/name"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates the private module version" do
        updated_file = updated_dependency_files.find { |file| file.name == "main.tf" }

        expect(updated_file.content).to include(<<~HCL)
          terraform {
            required_providers {
              example = {
                source  = "registry.example.org/namespace/name"
                version = "1.0.1"
              }
            }
          }
        HCL
      end
    end

    context "with a valid legacy dependency file" do
      let(:project_name) { "git_tags_011" }
      let(:dependencies) do
        [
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
                branch: nil,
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
                branch: nil,
                ref: "tags/0.3.7"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      specify { expect(updated_dependency_files).to all(be_a(Dependabot::DependencyFile)) }
      specify { expect(updated_dependency_files.length).to eq(1) }
    end

    context "with a valid HCL2 dependency file" do
      let(:project_name) { "git_tags_012" }
      let(:dependencies) do
        [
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
                branch: nil,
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
                branch: nil,
                ref: "tags/0.3.7"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      specify { expect(updated_dependency_files).to all(be_a(Dependabot::DependencyFile)) }
      specify { expect(updated_dependency_files.length).to eq(1) }
    end

    describe "the updated file" do
      let(:dependencies) do
        [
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
                branch: nil,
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
                branch: nil,
                ref: "tags/0.3.7"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      context "with a legacy git dependency" do
        let(:project_name) { "git_tags_011" }

        it "updates the requirement" do
          updated_file = updated_dependency_files.find { |file| file.name == "main.tf" }

          expect(updated_file.content).to include(
            <<~DEP
              module "origin_label" {
                source     = "git::https://github.com/cloudposse/terraform-null-label.git?ref=tags/0.4.1"
            DEP
          )
        end

        it "doesn't update the duplicate" do
          updated_file = updated_dependency_files.find { |file| file.name == "main.tf" }

          expect(updated_file.content).to include(
            <<~DEP
              module "duplicate_label" {
                source     = "git::https://github.com/cloudposse/terraform-null-label.git?ref=tags/0.3.7"
            DEP
          )
        end
      end

      context "with an hcl2-based git dependency" do
        let(:project_name) { "git_tags_012" }

        it "updates the requirement" do
          updated_file = updated_dependency_files.find { |file| file.name == "main.tf" }

          expect(updated_file.content).to include(
            <<~DEP
              module "origin_label" {
                source     = "git::https://github.com/cloudposse/terraform-null-label.git?ref=tags/0.4.1"
            DEP
          )
        end

        it "doesn't update the duplicate" do
          updated_file = updated_dependency_files.find { |file| file.name == "main.tf" }

          expect(updated_file.content).to include(
            <<~DEP
              module "duplicate_label" {
                source     = "git::https://github.com/cloudposse/terraform-null-label.git?ref=tags/0.3.7"
            DEP
          )
        end
      end

      context "with string-keyed source details" do
        let(:project_name) { "git_tags_012" }
        let(:dependencies) do
          [
            Dependabot::Dependency.new(
              name: "origin_label",
              version: "0.4.1",
              previous_version: "0.3.7",
              requirements: [{
                requirement: nil,
                groups: [],
                file: "main.tf",
                source: {
                  "type" => "git",
                  "url" => "https://github.com/cloudposse/terraform-null-label.git",
                  "branch" => nil,
                  "ref" => "tags/0.4.1"
                }
              }],
              previous_requirements: [{
                requirement: nil,
                groups: [],
                file: "main.tf",
                source: {
                  "type" => "git",
                  "url" => "https://github.com/cloudposse/terraform-null-label.git",
                  "branch" => nil,
                  "ref" => "tags/0.3.7"
                }
              }],
              package_manager: "terraform"
            )
          ]
        end

        it "updates the requirement" do
          updated_file = updated_dependency_files.find { |file| file.name == "main.tf" }

          expect(updated_file.content).to include(
            <<~DEP
              module "origin_label" {
                source     = "git::https://github.com/cloudposse/terraform-null-label.git?ref=tags/0.4.1"
            DEP
          )
        end
      end

      context "with an up-to-date hcl2-based git dependency" do
        let(:project_name) { "hcl2" }

        it "shows no updates" do
          expect { updated_dependency_files }.to raise_error do |error|
            expect(error.message).to eq("Content didn't change!")
            expect(Dependabot::ErrorReportContext.build(error: error)).to eq(
              "dependency-names" => ["origin_label"],
              "dependency-files" => ["main.tf"],
              "unchanged-file" => "main.tf"
            )
          end
        end
      end

      context "with a legacy registry dependency" do
        let(:project_name) { "registry" }
        let(:dependencies) do
          [
            Dependabot::Dependency.new(
              name: "hashicorp/consul/aws",
              version: "0.3.1",
              previous_version: "0.1.0",
              requirements: [{
                requirement: "0.3.1",
                groups: [],
                file: "main.tf",
                source: {
                  type: "registry",
                  registry_hostname: "registry.terraform.io",
                  module_identifier: "hashicorp/consul/aws"
                }
              }],
              previous_requirements: [{
                requirement: "0.1.0",
                groups: [],
                file: "main.tf",
                source: {
                  type: "registry",
                  registry_hostname: "registry.terraform.io",
                  module_identifier: "hashicorp/consul/aws"
                }
              }],
              package_manager: "terraform"
            )
          ]
        end

        it "updates the requirement" do
          updated_file = updated_dependency_files.find { |file| file.name == "main.tf" }

          expect(updated_file.content).to include(
            <<~DEP
              module "consul" {
                source = "hashicorp/consul/aws"
                version = "0.3.1"
            DEP
          )
        end
      end

      context "with a legacy registry dependency with v-prefix" do
        let(:project_name) { "registry_with_v_prefix" }
        let(:dependencies) do
          [
            Dependabot::Dependency.new(
              name: "hashicorp/consul/aws",
              version: "0.3.1",
              previous_version: "v0.1.0",
              requirements: [{
                requirement: "0.3.1",
                groups: [],
                file: "main.tf",
                source: {
                  type: "registry",
                  registry_hostname: "registry.terraform.io",
                  module_identifier: "hashicorp/consul/aws"
                }
              }],
              previous_requirements: [{
                requirement: "v0.1.0",
                groups: [],
                file: "main.tf",
                source: {
                  type: "registry",
                  registry_hostname: "registry.terraform.io",
                  module_identifier: "hashicorp/consul/aws"
                }
              }],
              package_manager: "terraform"
            )
          ]
        end

        it "updates the requirement and drops the v-prefix" do
          updated_file = updated_dependency_files.find { |file| file.name == "main.tf" }

          expect(updated_file.content).to include(
            <<~DEP
              module "consul" {
                source = "hashicorp/consul/aws"
                version = "0.3.1"
            DEP
          )
        end
      end

      context "with an hcl2-based registry dependency" do
        let(:project_name) { "registry_012" }
        let(:dependencies) do
          [
            Dependabot::Dependency.new(
              name: "hashicorp/consul/aws",
              version: "0.3.1",
              previous_version: "0.1.0",
              requirements: [{
                requirement: "0.3.1",
                groups: [],
                file: "main.tf",
                source: {
                  type: "registry",
                  registry_hostname: "registry.terraform.io",
                  module_identifier: "hashicorp/consul/aws"
                }
              }],
              previous_requirements: [{
                requirement: "0.1.0",
                groups: [],
                file: "main.tf",
                source: {
                  type: "registry",
                  registry_hostname: "registry.terraform.io",
                  module_identifier: "hashicorp/consul/aws"
                }
              }],
              package_manager: "terraform"
            )
          ]
        end

        it "updates the requirement" do
          updated_file = updated_dependency_files.find { |file| file.name == "main.tf" }

          expect(updated_file.content).to include(
            <<~DEP
              module "consul" {
                source  = "hashicorp/consul/aws"
                version = "0.3.1"
            DEP
          )
        end
      end
    end

    context "with an hcl2-based registry dependency with a v-prefix" do
      let(:project_name) { "registry_012_with_v_prefix" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "hashicorp/consul/aws",
            version: "0.3.1",
            previous_version: "v0.1.0",
            requirements: [{
              requirement: "0.3.1",
              groups: [],
              file: "main.tf",
              source: {
                type: "registry",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/consul/aws"
              }
            }],
            previous_requirements: [{
              requirement: "v0.1.0",
              groups: [],
              file: "main.tf",
              source: {
                type: "registry",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/consul/aws"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates the requirement and drops the v-prefix" do
        updated_file = updated_dependency_files.find { |file| file.name == "main.tf" }

        expect(updated_file.content).to include(
          <<~DEP
            module "consul" {
              source  = "hashicorp/consul/aws"
              version = "0.3.1"
          DEP
        )
      end
    end

    context "with an hcl-based terragrunt file" do
      let(:project_name) { "terragrunt_hcl" }

      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "gruntwork-io/modules-example",
            version: "0.0.5",
            previous_version: "0.0.2",
            requirements: [{
              requirement: nil,
              groups: [],
              file: "terragrunt.hcl",
              source: {
                type: "git",
                url: "git@github.com:gruntwork-io/modules-example.git",
                branch: nil,
                ref: "v0.0.5"
              }
            }],
            previous_requirements: [{
              requirement: nil,
              groups: [],
              file: "terragrunt.hcl",
              source: {
                type: "git",
                url: "git@github.com:gruntwork-io/modules-example.git",
                branch: nil,
                ref: "v0.0.2"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates the requirement" do
        updated_file = updated_dependency_files.find { |file| file.name == "terragrunt.hcl" }

        expect(updated_file.content).to include(
          <<~DEP
            source = "git::git@github.com:gruntwork-io/modules-example.git//consul?ref=v0.0.5"
          DEP
        )
      end
    end

    context "with a required provider" do
      let(:project_name) { "registry_provider" }

      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "hashicorp/aws",
            version: "3.40.0",
            previous_version: "3.37.0",
            requirements: [{
              requirement: "3.40.0",
              groups: [],
              file: "main.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/aws"
              }
            }],
            previous_requirements: [{
              requirement: "3.37.0",
              groups: [],
              file: "main.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/aws"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates the requirement" do
        updated_file = updated_dependency_files.find { |file| file.name == "main.tf" }

        expect(updated_file.content).to include(
          <<~DEP
            terraform {
              required_version = ">= 0.12"

              required_providers {
                http = {
                  source  = "hashicorp/http"
                  version = "~> 2.0"
                }

                aws = {
                  source  = "hashicorp/aws"
                  version = "3.40.0"
          DEP
        )
      end
    end

    context "with a required provider block with multiple versions" do
      let(:project_name) { "registry_provider_compound_local_name" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "hashicorp/http",
            version: "3.0",
            previous_version: "2.0",
            requirements: [{
              requirement: "3.0",
              groups: [],
              file: "main.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/http"
              }
            }],
            previous_requirements: [{
              requirement: "2.0",
              groups: [],
              file: "main.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/http"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates the requirement" do
        updated_file = updated_dependency_files.find { |file| file.name == "main.tf" }

        expect(updated_file.content).to include(
          <<~DEP
            terraform {
              required_providers {
                hashicorp-http = {
                  source  = "hashicorp/http"
                  version = "3.0"
                }
                mycorp-http = {
                  source  = "mycorp/http"
                  version = "1.0"
          DEP
        )
      end
    end

    context "with a versions file" do
      let(:project_name) { "versions_file" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "hashicorp/random",
            version: "3.1.0",
            previous_version: "3.0.0",
            requirements: [{
              requirement: "3.1.0",
              groups: [],
              file: "versions.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/random"
              }
            }],
            previous_requirements: [{
              requirement: "3.0.0",
              groups: [],
              file: "versions.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/random"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates the requirement" do
        updated_file = updated_dependency_files.find { |file| file.name == "versions.tf" }

        expect(updated_file.content).to include(
          <<~DEP
            terraform {
              required_providers {
                random = {
                  source  = "hashicorp/random"
                  version = ">= 3.1.0"
          DEP
        )
      end
    end

    context "when updating an up-to-date terraform project with a lockfile" do
      let(:project_name) { "up-to-date_lockfile" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "hashicorp/aws",
            version: "3.45.0",
            previous_version: "3.37.0",
            requirements: [{
              requirement: ">= 3.37.0, < 3.46.0",
              groups: [],
              file: "versions.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/aws"
              }
            }],
            previous_requirements: [{
              requirement: ">= 3.37.0, < 3.46.0",
              groups: [],
              file: "versions.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/aws"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "raises an error" do
        expect { updated_dependency_files }.to raise_error do |error|
          expect(error.message).to eq("No files changed!")
          expect(Dependabot::ErrorReportContext.build(error: error)).to match(
            "dependency-names" => ["hashicorp/aws"],
            "dependency-files" => contain_exactly("main.tf", "versions.tf", ".terraform.lock.hcl")
          )
        end
      end
    end

    context "when using versions.tf with a lockfile present" do
      let(:project_name) { "lockfile" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "hashicorp/aws",
            version: "3.42.0",
            previous_version: "3.37.0",
            requirements: [{
              requirement: "3.42.0",
              groups: [],
              file: "versions.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/aws"
              }
            }],
            previous_requirements: [{
              requirement: "3.37.0",
              groups: [],
              file: "versions.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/aws"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "does not update requirements in the `versions.tf` file" do
        updated_file = files.find { |file| file.name == "versions.tf" }

        expect(updated_file.content).to include(
          <<~DEP
            terraform {
              required_providers {
                random = {
                  source  = "hashicorp/random"
                  version = "3.0.0"
                }

                aws = {
                  source  = "hashicorp/aws"
                  version = ">= 3.37.0, < 3.46.0"
                }
              }
            }
          DEP
        )
      end

      it "locks aws to the selected version and preserves its constraints" do
        original_lockfile = files.find { |file| file.name == ".terraform.lock.hcl" }.content
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                             **kwargs|
          if command.start_with?("terraform providers lock")
            expect(command).to match(
              %r{\Aterraform providers lock -platform=linux_amd64 registry\.terraform\.io/hashicorp/aws( -no-color)?\z}
            )
            File.write(
              ".terraform.lock.hcl",
              original_lockfile.sub('version     = "3.37.0"', 'version     = "3.42.0"')
                               .sub(">= 3.37.0, < 3.46.0", ">= 3.42.0, < 3.46.0")
            )
            ""
          else
            original.call(command, **kwargs)
          end
        end
        actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

        expect(actual_lockfile.content).to include(
          <<~DEP
            provider "registry.terraform.io/hashicorp/aws" {
              version     = "3.42.0"
              constraints = ">= 3.42.0, < 3.46.0"
          DEP
        )
      end

      it "does not update the http requirement in the lockfile" do
        actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

        expect(actual_lockfile.content).to include(
          <<~DEP
            provider "registry.terraform.io/hashicorp/random" {
              version     = "3.0.0"
              constraints = "3.0.0"
              hashes = [
                "h1:yhHJpb4IfQQfuio7qjUXuUFTU/s+ensuEpm23A+VWz0=",
                "zh:0fcb00ff8b87dcac1b0ee10831e47e0203a6c46aafd76cb140ba2bab81f02c6b",
                "zh:123c984c0e04bad910c421028d18aa2ca4af25a153264aef747521f4e7c36a17",
                "zh:287443bc6fd7fa9a4341dec235589293cbcc6e467a042ae225fd5d161e4e68dc",
                "zh:2c1be5596dd3cca4859466885eaedf0345c8e7628503872610629e275d71b0d2",
                "zh:684a2ef6f415287944a3d966c4c8cee82c20e393e096e2f7cdcb4b2528407f6b",
                "zh:7625ccbc6ff17c2d5360ff2af7f9261c3f213765642dcd84e84ae02a3768fd51",
                "zh:9a60811ab9e6a5bfa6352fbb943bb530acb6198282a49373283a8fa3aa2b43fc",
                "zh:c73e0eaeea6c65b1cf5098b101d51a2789b054201ce7986a6d206a9e2dacaefd",
                "zh:e8f9ed41ac83dbe407de9f0206ef1148204a0d51ba240318af801ffb3ee5f578",
                "zh:fbdd0684e62563d3ac33425b0ac9439d543a3942465f4b26582bcfabcb149515",
              ]
            }
          DEP
        )
      end

      context "when the selected provider requirement is unchanged" do
        let(:base_versions_tf) do
          project_dependency_files(project_name).find do |file|
            file.name == "versions.tf"
          end.content
        end
        let(:versions_tf_override) { base_versions_tf }
        let(:files) do
          super().map do |file|
            if file.name == ".terraform.lock.hcl"
              file.dup.tap do |copy|
                copy.content = copy.content.sub(
                  %r{(provider "registry\.terraform\.io/hashicorp/aws" \{.*?hashes = \[\n)\s*"h1:[^"]+",\n}m,
                  '\1'
                )
              end
            elsif file.name == "versions.tf"
              file.dup.tap { |copy| copy.content = versions_tf_override }
            else
              file
            end
          end
        end
        let(:repo_contents_path) do
          path = build_tmp_repo(project_name)
          File.write(File.join(path, "versions.tf"), versions_tf_override)
          system("git", "-C", path, "add", "versions.tf")
          system(
            "git",
            "-C",
            path,
            "-c",
            "user.name=Dependabot",
            "-c",
            "user.email=dependabot@example.com",
            "commit",
            "--quiet",
            "-m",
            "Update provider fixture"
          )
          path
        end
        let(:provider_dependency_name) { "hashicorp/aws" }
        let(:dependencies) do
          [
            Dependabot::Dependency.new(
              name: provider_dependency_name,
              version: "3.42.0",
              previous_version: "3.37.0",
              requirements: [{
                requirement: "*",
                groups: [],
                file: "versions.tf",
                source: {
                  type: "provider",
                  registry_hostname: "registry.terraform.io",
                  module_identifier: "hashicorp/aws"
                }
              }],
              previous_requirements: [{
                requirement: "*",
                groups: [],
                file: "versions.tf",
                source: {
                  type: "provider",
                  registry_hostname: "registry.terraform.io",
                  module_identifier: "hashicorp/aws"
                }
              }],
              package_manager: "terraform"
            )
          ]
        end

        def write_resolved_lockfile(version, constraints)
          lockfile = files.find { |file| file.name == ".terraform.lock.hcl" }.content
          lockfile = lockfile.sub('version     = "3.37.0"', %(version     = "#{version}"))
          lockfile = if constraints
                       lockfile.sub('constraints = ">= 3.37.0, < 3.46.0"', %(constraints = "#{constraints}"))
                     else
                       lockfile.sub("  constraints = \">= 3.37.0, < 3.46.0\"\n", "")
                     end
          File.write(".terraform.lock.hcl", lockfile)
          ""
        end

        shared_context "with a stubbed provider lock" do
          let(:resolved_version) { "3.42.0" }
          let(:resolved_constraints) { ">= 3.37.0, < 3.46.0" }
          let(:expect_pin_override) { true }
          let(:reject_pinned_lock) { false }
          let(:lock_override_states) { [] }

          def stub_provider_lock(command)
            pinned = File.exist?("zz_dependabot_override.tf")
            lock_override_states << pinned
            expect(command).to eq(
              "terraform providers lock -platform=linux_amd64 registry.terraform.io/hashicorp/aws"
            )
            if pinned
              expect(File.read("zz_dependabot_override.tf")).to include(
                'source  = "registry.terraform.io/hashicorp/aws"', "= 3.42.0"
              )
            end
            if pinned && reject_pinned_lock
              raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                message: "no available releases match the given constraints", error_context: {}
              )
            end
            expect(pinned).to eq(expect_pin_override)
            write_resolved_lockfile(resolved_version, resolved_constraints)
          end

          before do
            allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                                 **kwargs|
              if command.start_with?("terraform providers lock")
                stub_provider_lock(command)
              else
                original.call(command, **kwargs)
              end
            end
          end
        end

        context "when the target has no version constraint" do
          include_context "with a stubbed provider lock"
          let(:resolved_constraints) { "3.42.0" }
          let(:provider_dependency_name) { "aws" }
          let(:versions_tf_override) do
            <<~HCL
              terraform {
                required_providers {
                  aws = {}
                  random = {
                    source  = "hashicorp/random"
                    version = "3.0.0"
                  }
                }
              }
            HCL
          end

          it "does not pin a following provider" do
            actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

            aggregate_failures do
              expect(actual_lockfile.content).to include(
                %(provider "registry.terraform.io/hashicorp/aws" {\n  version     = "3.42.0")
              )
              expect(actual_lockfile.content).to include(
                %(provider "registry.terraform.io/hashicorp/random" {\n  version     = "3.0.0")
              )
              expect(File.read(File.join(repo_contents_path, "versions.tf"))).to include('version = "3.0.0"')
              expect(File.exist?(File.join(repo_contents_path, "zz_dependabot_override.tf"))).to be(false)

              aws_lock_entry = actual_lockfile.content.match(
                %r{provider "registry\.terraform\.io/hashicorp/aws" \{.*?^\}}m
              ).to_s
              expect(aws_lock_entry).not_to include("constraints")
            end
          end
        end

        context "with an implicit provider source" do
          include_context "with a stubbed provider lock"

          let(:versions_tf_override) do
            base_versions_tf.sub('source  = "hashicorp/aws"' + "\n", "")
          end

          it "uses the selected version without raising" do
            actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

            expect(actual_lockfile.content).to include(
              %(provider "registry.terraform.io/hashicorp/aws" {\n  version     = "3.42.0")
            )
          end
        end

        context "with an inline provider declaration" do
          include_context "with a stubbed provider lock"

          let(:versions_tf_override) do
            base_versions_tf.sub(
              "    aws = {\n      source  = \"hashicorp/aws\"\n      version = \">= 3.37.0, < 3.46.0\"\n    }",
              '    aws = { source = "hashicorp/aws", version = ">= 3.37.0, < 3.46.0" }'
            )
          end

          it "uses the selected version without raising" do
            expect(versions_tf_override).to include(
              'aws = { source = "hashicorp/aws", version = ">= 3.37.0, < 3.46.0" }'
            )
            actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

            expect(actual_lockfile.content).to include(
              %(provider "registry.terraform.io/hashicorp/aws" {\n  version     = "3.42.0")
            )
          end
        end

        context "when the selected version is excluded by a root constraint" do
          include_context "with a stubbed provider lock"
          let(:resolved_version) { "3.45.0" }
          let(:resolved_constraints) { ">= 3.37.0, != 3.42.0, < 3.46.0" }
          let(:expect_pin_override) { false }
          let(:versions_tf_override) do
            base_versions_tf.sub(
              ">= 3.37.0, < 3.46.0", ">= 3.37.0, != 3.42.0, < 3.46.0"
            )
          end

          it "uses the normal resolution and preserves the exclusion" do
            actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

            expect(actual_lockfile.content).to include(
              %(provider "registry.terraform.io/hashicorp/aws" {\n  version     = "3.45.0")
            )
            expect(actual_lockfile.content).to include("!= 3.42.0")
          end
        end

        context "when the root already requires the selected version exactly" do
          include_context "with a stubbed provider lock"
          let(:resolved_constraints) { "3.42.0" }
          let(:expect_pin_override) { false }
          let(:versions_tf_override) do
            base_versions_tf.sub(">= 3.37.0, < 3.46.0", "= 3.42.0")
          end

          it "retains the original exact constraint in the lockfile" do
            actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

            expect(actual_lockfile.content).to include('constraints = "3.42.0"')
          end
        end

        context "when an existing root override remaps the provider" do
          let(:override_contents) do
            <<~HCL
              terraform {
                required_providers {
                  aws = {
                    source = "hashicorp/random"
                  }
                  aws-alt = {
                    source = "hashicorp/aws"
                  }
                }
              }
            HCL
          end
          let(:files) do
            super() + [Dependabot::DependencyFile.new(name: "z_override.tf", content: override_contents)]
          end
          let(:repo_contents_path) do
            path = super()
            File.write(File.join(path, "z_override.tf"), override_contents)
            system("git", "-C", path, "add", "z_override.tf")
            system(
              "git",
              "-C",
              path,
              "-c",
              "user.name=Dependabot",
              "-c",
              "user.email=dependabot@example.com",
              "commit",
              "--quiet",
              "-m",
              "Add override fixture"
            )
            path
          end

          it "does not pin using a provider name overridden at the root" do
            override_contents_seen = []
            allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                                 **kwargs|
              if command.start_with?("terraform providers lock")
                override_contents_seen << File.read("zz_dependabot_override.tf") if
                  File.exist?("zz_dependabot_override.tf")
                write_resolved_lockfile("3.45.0", ">= 3.37.0, < 3.46.0")
              else
                original.call(command, **kwargs)
              end
            end

            actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

            expect(actual_lockfile.content).to include('provider "registry.terraform.io/hashicorp/aws"')
            expect(override_contents_seen).to be_empty
          end
        end

        context "when a root JSON override declares required providers" do
          let(:source) { Dependabot::Source.new(provider: "github", repo: "gocardless/bump", directory: "/") }
          let(:override_contents) do
            '{"terraform":{"required_providers":{"aws":{"source":"hashicorp/aws",' \
              '"version":">= 3.37.0, != 3.42.0, < 3.46.0"}}}}'
          end
          let(:repo_contents_path) do
            path = super()
            File.write(File.join(path, "_override.tf.json"), override_contents)
            system("git", "-C", path, "add", "_override.tf.json")
            system(
              "git",
              "-C",
              path,
              "-c",
              "user.name=Dependabot",
              "-c",
              "user.email=dependabot@example.com",
              "commit",
              "--quiet",
              "-m",
              "Add JSON override"
            )
            path
          end
          let(:files) do
            Dependabot::Terraform::FileFetcher.new(
              source: source, credentials: [], repo_contents_path: repo_contents_path
            ).files
          end

          it "parses the project and uses normal lock resolution without generating a pin override" do
            parsed = Dependabot::Terraform::FileParser.new(dependency_files: files, source: source).parse
            expect(parsed.map(&:name)).to include("hashicorp/aws")
            expect(files.map(&:name)).to include("_override.tf.json")

            override_contents_seen = []
            allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                                 **kwargs|
              if command.start_with?("terraform providers lock")
                override_contents_seen << File.read("zz_dependabot_override.tf") if
                  File.exist?("zz_dependabot_override.tf")
                write_resolved_lockfile("3.45.0", ">= 3.37.0, != 3.42.0, < 3.46.0")
              else
                original.call(command, **kwargs)
              end
            end

            actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

            expect(actual_lockfile.content).to include(
              %(provider "registry.terraform.io/hashicorp/aws" {\n  version     = "3.45.0")
            )
            expect(override_contents_seen).to be_empty
          end
        end

        context "when the generated override path is a dangling symlink" do
          let(:symlink_target) { "#{repo_contents_path}-dangling-target" }
          let(:repo_contents_path) do
            path = super()
            File.symlink(symlink_target, File.join(path, "zz_dependabot_override.tf"))
            system("git", "-C", path, "add", "zz_dependabot_override.tf")
            system(
              "git",
              "-C",
              path,
              "-c",
              "user.name=Dependabot",
              "-c",
              "user.email=dependabot@example.com",
              "commit",
              "--quiet",
              "-m",
              "Add dangling generated override symlink"
            )
            path
          end

          after { FileUtils.rm_f(symlink_target) }

          it "does not write through the dangling symlink" do
            original_lockfile = T.must(files.find { |file| file.name == ".terraform.lock.hcl" }).content
            allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                                 **kwargs|
              if command.start_with?("terraform providers lock")
                File.write(
                  ".terraform.lock.hcl",
                  original_lockfile.sub('version     = "3.37.0"', 'version     = "3.45.0"')
                )
                ""
              else
                original.call(command, **kwargs)
              end
            end

            expect { updated_dependency_files }.not_to raise_error
            expect(File.exist?(symlink_target)).to be(false)
          end
        end

        context "when a root provider override exists on disk but was not fetched" do
          let(:on_disk_override_name) { "_override.tf" }
          let(:on_disk_override_contents) do
            <<~HCL
              terraform {
                required_providers {
                  random = {
                    source = "hashicorp/random"
                  }
                }
              }
            HCL
          end
          let(:repo_contents_path) do
            path = super()
            File.write(File.join(path, on_disk_override_name), on_disk_override_contents)
            system("git", "-C", path, "add", on_disk_override_name)
            system(
              "git",
              "-C",
              path,
              "-c",
              "user.name=Dependabot",
              "-c",
              "user.email=dependabot@example.com",
              "commit",
              "--quiet",
              "-m",
              "Add excluded provider override"
            )
            path
          end

          it "skips pinning based on the working directory override" do
            expect(files.map(&:name)).not_to include(on_disk_override_name)
            override_contents_seen = []
            original_lockfile = T.must(files.find { |file| file.name == ".terraform.lock.hcl" }).content
            allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                                 **kwargs|
              if command.start_with?("terraform providers lock")
                override_contents_seen << File.read("zz_dependabot_override.tf") if
                  File.exist?("zz_dependabot_override.tf")
                File.write(
                  ".terraform.lock.hcl",
                  original_lockfile.sub('version     = "3.37.0"', 'version     = "3.45.0"')
                )
                ""
              else
                original.call(command, **kwargs)
              end
            end

            expect { updated_dependency_files }.not_to raise_error
            expect(override_contents_seen).to be_empty
          end

          context "when the on-disk override is JSON" do
            let(:on_disk_override_name) { "_override.tf.json" }
            let(:on_disk_override_contents) do
              '{"terraform":{"required_providers":{"random":{"source":"hashicorp/random"}}}}'
            end

            it "also skips pinning" do
              original_lockfile = T.must(files.find { |file| file.name == ".terraform.lock.hcl" }).content
              override_seen = false
              allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                                   **kwargs|
                if command.start_with?("terraform providers lock")
                  override_seen = File.exist?("zz_dependabot_override.tf")
                  File.write(
                    ".terraform.lock.hcl",
                    original_lockfile.sub('version     = "3.37.0"', 'version     = "3.45.0"')
                  )
                  ""
                else
                  original.call(command, **kwargs)
                end
              end

              expect { updated_dependency_files }.not_to raise_error
              expect(override_seen).to be(false)
            end
          end
        end

        it "runs the provider lock command once for a successful selected-version update" do
          original_lockfile = T.must(files.find { |file| file.name == ".terraform.lock.hcl" }).content
          allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                               **kwargs|
            if command.start_with?("terraform providers lock")
              File.write(
                ".terraform.lock.hcl",
                original_lockfile.sub('version     = "3.37.0"', 'version     = "3.42.0"')
              )
              ""
            else
              original.call(command, **kwargs)
            end
          end

          updated_dependency_files

          expect(Dependabot::SharedHelpers).to have_received(:run_shell_command).with(
            "terraform providers lock -platform=linux_amd64 registry.terraform.io/hashicorp/aws",
            fingerprint: "terraform providers lock <platforms> <provider_source>",
            env: anything
          ).once
        end

        it "does not retry the normal lock after a non-constraint pin failure" do
          lock_commands = 0
          allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                               **kwargs|
            if command.start_with?("terraform providers lock")
              lock_commands += 1
              if File.exist?("zz_dependabot_override.tf")
                raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                  message: "provider download failed",
                  error_context: {}
                )
              end
            end
            original.call(command, **kwargs)
          end

          expect { updated_dependency_files }
            .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, /provider download failed/)
          expect(lock_commands).to eq(1)
          expect(File.exist?(File.join(repo_contents_path, "zz_dependabot_override.tf"))).to be(false)
        end

        it "retries the normal lock when the constraint error wraps across lines" do
          lock_commands = 0
          allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                               **kwargs|
            if command.start_with?("terraform providers lock")
              lock_commands += 1
              if File.exist?("zz_dependabot_override.tf")
                raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                  message: "no available releases\n match the given constraints",
                  error_context: {}
                )
              end
              write_resolved_lockfile("3.45.0", ">= 3.37.0, < 3.46.0")
            else
              original.call(command, **kwargs)
            end
          end

          actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

          expect(actual_lockfile.content).to include(
            %(provider "registry.terraform.io/hashicorp/aws" {\n  version     = "3.45.0")
          )
          expect(lock_commands).to eq(2)
        end

        context "when a local module is outside the config directory but inside the checkout" do
          let(:child_contents) { "# Local module\n" }
          let(:files) do
            super().map { |file| file.dup.tap { |copy| copy.directory = "/envs/prod" } }
          end
          let(:repo_contents_path) do
            path = super()
            config = File.join(path, "envs/prod")
            child = File.join(path, "modules/example")
            FileUtils.mkdir_p([config, child])
            files.each { |file| File.write(File.join(config, file.name), file.content) }
            File.write(File.join(config, "main.tf"), %(module "example" { source = "../../modules/example" }))
            File.write(File.join(child, "main.tf"), child_contents)
            system("git", "-C", path, "add", "envs/prod", "modules/example")
            system(
              "git",
              "-C",
              path,
              "-c",
              "user.name=Dependabot",
              "-c",
              "user.email=dependabot@example.com",
              "commit",
              "--quiet",
              "-m",
              "Add nested fixture"
            )
            path
          end

          it "pins the selected provider version" do
            original_lockfile = T.must(files.find { |file| file.name == ".terraform.lock.hcl" }).content
            override_seen = []
            allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                                 **kwargs|
              if command.start_with?("terraform providers lock")
                override_seen << File.exist?("zz_dependabot_override.tf")
                File.write(
                  ".terraform.lock.hcl",
                  original_lockfile.sub('version     = "3.37.0"', 'version     = "3.42.0"')
                )
                ""
              else
                original.call(command, **kwargs)
              end
            end

            updated_dependency_files

            expect(override_seen).to eq([true])
          end

          context "when the local module already has the selected exact constraint" do
            let(:child_contents) do
              <<~HCL
                terraform {
                  required_providers {
                    aws = {
                      source = "hashicorp/aws"
                      version = "= 3.42.0"
                    }
                  }
                }
              HCL
            end

            it "uses normal resolution to preserve the child constraint" do
              original_lockfile = T.must(files.find { |file| file.name == ".terraform.lock.hcl" }).content
              override_seen = []
              allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                                   **kwargs|
                if command.start_with?("terraform providers lock")
                  override_seen << File.exist?("zz_dependabot_override.tf")
                  File.write(
                    ".terraform.lock.hcl",
                    original_lockfile.sub('version     = "3.37.0"', 'version     = "3.42.0"')
                  )
                  ""
                else
                  original.call(command, **kwargs)
                end
              end

              updated_dependency_files

              expect(override_seen).to eq([false])
            end
          end
        end

        context "with ambiguous local provider names" do
          include_context "with a stubbed provider lock"
          let(:resolved_version) { "3.45.0" }
          let(:expect_pin_override) { false }
          let(:versions_tf_override) do
            <<~HCL
              terraform {
                required_providers {
                  aws = {
                    source  = "hashicorp/aws"
                    version = ">= 3.37.0, < 3.46.0"
                  }
                  aws-alt = {
                    source  = "hashicorp/aws"
                    version = ">= 3.37.0, < 3.46.0"
                  }
                }
              }
            HCL
          end

          it "falls back to the normal lockfile resolution without raising" do
            actual_lockfile = nil
            expect do
              actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }
            end.not_to raise_error

            expect(actual_lockfile.content).to include(
              %(provider "registry.terraform.io/hashicorp/aws" {\n  version     = "3.45.0")
            )
            expect(File.exist?(File.join(repo_contents_path, "zz_dependabot_override.tf"))).to be(false)
          end
        end

        context "when the target provider is only declared in a nested module" do
          include_context "with a stubbed provider lock"
          let(:resolved_version) { "3.45.0" }
          let(:expect_pin_override) { false }
          let(:versions_tf_override) do
            <<~HCL
              terraform {
                required_providers {
                  aws = {
                    source  = "hashicorp/random"
                    version = "3.0.0"
                  }
                }
              }
            HCL
          end
          let(:nested_provider_file) do
            Dependabot::DependencyFile.new(
              name: "modules/child/versions.tf",
              content: <<~HCL
                terraform {
                  required_providers {
                    aws = {
                      source  = "hashicorp/aws"
                      version = ">= 3.37.0, < 3.46.0"
                    }
                  }
                }
              HCL
            )
          end
          let(:files) do
            super().map do |file|
              if file.name == "main.tf"
                file.dup.tap { |copy| copy.content = %(module "child" { source = "./modules/child" }) }
              else
                file
              end
            end + [nested_provider_file]
          end
          let(:repo_contents_path) do
            path = super()
            File.write(File.join(path, "main.tf"), %(module "child" { source = "./modules/child" }))
            child_path = File.join(path, "modules/child")
            FileUtils.mkdir_p(child_path)
            child_config = File.join(child_path, File.basename(nested_provider_file.name))
            File.write(child_config, nested_provider_file.content)
            system("git", "-C", path, "add", "main.tf", child_config)
            system(
              "git",
              "-C",
              path,
              "-c",
              "user.name=Dependabot",
              "-c",
              "user.email=dependabot@example.com",
              "commit",
              "--quiet",
              "-m",
              "Add local child module fixture"
            )
            path
          end

          it "does not use the nested provider name to override the root provider" do
            actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

            aggregate_failures do
              expect(actual_lockfile.content).to include(
                %(provider "registry.terraform.io/hashicorp/aws" {\n  version     = "3.45.0")
              )
              expect(File.read(File.join(repo_contents_path, "versions.tf"))).to include(
                'source  = "hashicorp/random"'
              )
              expect(File.exist?(File.join(repo_contents_path, "zz_dependabot_override.tf"))).to be(false)
            end
          end

          context "when the root also declares the target but the child excludes the selected version" do
            let(:reject_pinned_lock) { true }
            let(:resolved_constraints) { ">= 3.37.0, != 3.42.0, < 3.46.0" }
            let(:versions_tf_override) { base_versions_tf }
            let(:nested_provider_file) do
              super().tap do |file|
                file.content = file.content.sub(
                  ">= 3.37.0, < 3.46.0", ">= 3.37.0, != 3.42.0, < 3.46.0"
                )
              end
            end

            it "falls back to normal resolution when the pinned lock fails" do
              actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

              expect(lock_override_states).to eq([true, false])
              expect(actual_lockfile.content).to include(
                %(provider "registry.terraform.io/hashicorp/aws" {\n  version     = "3.45.0")
              )
              expect(actual_lockfile.content).to include("!= 3.42.0")
            end
          end

          context "when a child requires the selected version exactly" do
            let(:resolved_version) { "3.42.0" }
            let(:resolved_constraints) { "~> 3.0, 3.42.0" }
            let(:versions_tf_override) do
              base_versions_tf.sub(">= 3.37.0, < 3.46.0", "~> 3.0")
            end
            let(:nested_provider_file) do
              super().tap do |file|
                file.content = file.content.sub("aws = {", "cloud = {")
                file.content = file.content.sub(">= 3.37.0, < 3.46.0", "= 3.42.0")
              end
            end

            it "retains the child module's exact constraint in the lockfile" do
              actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

              expect(actual_lockfile.content).to include(<<~LOCK)
                provider "registry.terraform.io/hashicorp/aws" {
                  version     = "3.42.0"
                  constraints = "~> 3.0, 3.42.0"
              LOCK
            end
          end

          context "when a child JSON config requires the selected version exactly" do
            let(:resolved_version) { "3.42.0" }
            let(:resolved_constraints) { "~> 3.0, 3.42.0" }
            let(:versions_tf_override) do
              base_versions_tf.sub(">= 3.37.0, < 3.46.0", "~> 3.0")
            end
            let(:nested_provider_file) do
              Dependabot::DependencyFile.new(
                name: "modules/child/versions.tf.json",
                content: <<~JSON
                  {
                    "terraform": {
                      "required_providers": {
                        "cloud": {
                          "source": "hashicorp/aws",
                          "version": "= 3.42.0"
                        }
                      }
                    }
                  }
                JSON
              )
            end

            it "retains the combined constraints in the lockfile" do
              actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

              expect(actual_lockfile.content).to include(<<~LOCK)
                provider "registry.terraform.io/hashicorp/aws" {
                  version     = "3.42.0"
                  constraints = "~> 3.0, 3.42.0"
              LOCK
            end
          end

          context "when a child provider block requires the selected version exactly" do
            let(:versions_tf_override) do
              base_versions_tf.sub(">= 3.37.0, < 3.46.0", "~> 3.0")
            end
            let(:nested_provider_file) do
              super().tap do |file|
                file.content = <<~HCL
                  provider "aws" {
                    version = "= 3.42.0"
                  }
                HCL
              end
            end

            it "preserves the legacy provider block's exact constraint during normal resolution" do
              override_seen = []
              allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                                   **kwargs|
                if command.start_with?("terraform providers lock")
                  override_seen << File.exist?("zz_dependabot_override.tf")
                  write_resolved_lockfile("3.42.0", "~> 3.0, 3.42.0")
                else
                  original.call(command, **kwargs)
                end
              end

              actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

              aggregate_failures do
                expect(actual_lockfile.content).to include(<<~LOCK)
                  provider "registry.terraform.io/hashicorp/aws" {
                    version     = "3.42.0"
                    constraints = "~> 3.0, 3.42.0"
                LOCK
                expect(override_seen).not_to be_empty
                expect(override_seen).to all(be(false))
              end
            end
          end

          context "when a child override file requires the selected version exactly" do
            let(:resolved_version) { "3.42.0" }
            let(:resolved_constraints) { "~> 3.0, >= 3.37.0, 3.42.0, < 3.46.0" }
            let(:versions_tf_override) do
              base_versions_tf.sub(">= 3.37.0, < 3.46.0", "~> 3.0")
            end
            let(:repo_contents_path) do
              path = super()
              child_path = File.join(path, "modules/child")
              File.write(
                File.join(child_path, "zz_dependabot_override.tf"),
                <<~HCL
                  terraform {
                    required_providers {
                      cloud = {
                        source  = "hashicorp/aws"
                        version = "= 3.42.0"
                      }
                    }
                  }
                HCL
              )
              system("git", "-C", path, "add", "modules/child/zz_dependabot_override.tf")
              system(
                "git",
                "-C",
                path,
                "-c",
                "user.name=Dependabot",
                "-c",
                "user.email=dependabot@example.com",
                "commit",
                "--quiet",
                "-m",
                "Add child provider override fixture"
              )
              path
            end

            it "preserves the child override's exact constraint during normal resolution" do
              actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

              expect(actual_lockfile.content).to include(<<~LOCK)
                provider "registry.terraform.io/hashicorp/aws" {
                  version     = "3.42.0"
                  constraints = "~> 3.0, >= 3.37.0, 3.42.0, < 3.46.0"
              LOCK
            end
          end

          context "when a child override splits provider source and version" do
            let(:versions_tf_override) do
              base_versions_tf.sub(">= 3.37.0, < 3.46.0", "~> 3.0")
            end
            let(:repo_contents_path) do
              path = super()
              child_path = File.join(path, "modules/child")
              File.write(
                File.join(child_path, "a_override.tf"),
                <<~HCL
                  provider "cloud" {
                    version = "= 3.42.0"
                  }
                HCL
              )
              File.write(
                File.join(child_path, "versions.tf"),
                <<~HCL
                  terraform {
                    required_providers {
                      cloud = {
                        source = "hashicorp/aws"
                      }
                    }
                  }
                HCL
              )
              system("git", "-C", path, "add", "modules/child/a_override.tf", "modules/child/versions.tf")
              system(
                "git",
                "-C",
                path,
                "-c",
                "user.name=Dependabot",
                "-c",
                "user.email=dependabot@example.com",
                "commit",
                "--quiet",
                "-m",
                "Add child provider override fixture"
              )
              path
            end

            it "retains the child override's exact constraint in the lockfile" do
              override_seen = []
              allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                                   **kwargs|
                if command.start_with?("terraform providers lock")
                  override_seen << File.exist?("zz_dependabot_override.tf")
                  write_resolved_lockfile("3.42.0", "~> 3.0, 3.42.0")
                else
                  original.call(command, **kwargs)
                end
              end

              actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

              aggregate_failures do
                expect(actual_lockfile.content).to include(<<~LOCK)
                  provider "registry.terraform.io/hashicorp/aws" {
                    version     = "3.42.0"
                    constraints = "~> 3.0, 3.42.0"
                LOCK
                expect(override_seen).not_to be_empty
                expect(override_seen).to all(be(false))
              end
            end
          end

          context "when a local module contains a comment-only Terraform file" do
            let(:versions_tf_override) { base_versions_tf }
            let(:repo_contents_path) do
              path = super()
              File.write(File.join(path, "main.tf"), %(module "child" { source = "./modules/child" }))
              child_path = File.join(path, "modules/child")
              FileUtils.mkdir_p(child_path)
              File.write(File.join(child_path, "outputs.tf"), "# Outputs are defined in the root module.\n")
              system("git", "-C", path, "add", "main.tf", "modules/child/outputs.tf")
              system(
                "git",
                "-C",
                path,
                "-c",
                "user.name=Dependabot",
                "-c",
                "user.email=dependabot@example.com",
                "commit",
                "--quiet",
                "-m",
                "Add comment-only child config"
              )
              path
            end

            it "still pins the selected provider version" do
              original_lockfile = T.must(files.find { |file| file.name == ".terraform.lock.hcl" }).content
              override_seen = []
              allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                                   **kwargs|
                if command.start_with?("terraform providers lock")
                  override_seen << File.exist?("zz_dependabot_override.tf")
                  File.write(
                    ".terraform.lock.hcl",
                    original_lockfile.sub('version     = "3.37.0"', 'version     = "3.45.0"')
                  )
                  ""
                else
                  original.call(command, **kwargs)
                end
              end

              updated_dependency_files

              expect(override_seen).to eq([true])
            end
          end

          context "when a module call uses a non-local source" do
            let(:versions_tf_override) { base_versions_tf }
            let(:repo_contents_path) do
              path = super()
              File.write(File.join(path, "main.tf"), %(module "external" { source = "hashicorp/consul/aws" }))
              system("git", "-C", path, "add", "main.tf")
              system(
                "git",
                "-C",
                path,
                "-c",
                "user.name=Dependabot",
                "-c",
                "user.email=dependabot@example.com",
                "commit",
                "--quiet",
                "-m",
                "Add registry module call"
              )
              path
            end

            it "uses normal lock resolution without generating a pin override" do
              original_lockfile = T.must(files.find { |file| file.name == ".terraform.lock.hcl" }).content
              override_seen = []
              allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                                   **kwargs|
                if command.start_with?("terraform providers lock")
                  override_seen << File.exist?("zz_dependabot_override.tf")
                  File.write(
                    ".terraform.lock.hcl",
                    original_lockfile.sub('version     = "3.37.0"', 'version     = "3.45.0"')
                  )
                  ""
                else
                  original.call(command, **kwargs)
                end
              end

              actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

              expect(actual_lockfile.content).to include(
                %(provider "registry.terraform.io/hashicorp/aws" {\n  version     = "3.45.0")
              )
              expect(override_seen).to eq([false])
            end
          end
        end
      end
    end

    context "when the lockfile has no entry for the provider (for example it was generated by OpenTofu)" do
      let(:project_name) { "lockfile_generated_by_opentofu" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "hashicorp/aws",
            version: "3.42.0",
            previous_version: "3.37.0",
            requirements: [{
              requirement: "3.42.0",
              groups: [],
              file: "versions.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/aws"
              }
            }],
            previous_requirements: [{
              requirement: "3.37.0",
              groups: [],
              file: "versions.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/aws"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "does not raise" do
        expect { updated_dependency_files }.not_to raise_error
      end

      it "updates the requirement in the `versions.tf` file" do
        updated_file = updated_dependency_files.find { |file| file.name == "versions.tf" }

        expect(updated_file.content).to include('version = "3.42.0"')
      end

      it "leaves the lockfile unchanged" do
        expect(updated_dependency_files.map(&:name)).not_to include(".terraform.lock.hcl")
      end
    end

    context "when using a lockfile with a private/unresolvable provider" do
      let(:project_name) { "lockfile_with_private_provider" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "hashicorp/aws",
            version: "3.42.0",
            previous_version: "3.37.0",
            requirements: [{
              requirement: "3.42.0",
              groups: [],
              file: "versions.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/aws"
              }
            }],
            previous_requirements: [{
              requirement: "3.37.0",
              groups: [],
              file: "versions.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/aws"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates the target provider in the lockfile despite the unresolvable provider" do
        actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

        expect(actual_lockfile.content).to include(
          <<~DEP
            provider "registry.terraform.io/hashicorp/aws" {
              version     = "3.42.0"
              constraints = ">= 3.42.0, < 3.46.0"
          DEP
        )
      end

      it "does not add the private provider to the lockfile" do
        actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

        expect(actual_lockfile.content).not_to include("acme-corp/nonexistent")
      end
    end

    context "when using versions.tf with a lockfile with multiple platforms present" do
      let(:project_name) { "lockfile_multiple_platforms" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "hashicorp/aws",
            version: "3.42.0",
            previous_version: "3.37.0",
            requirements: [{
              requirement: "3.42.0",
              groups: [],
              file: "versions.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/aws"
              }
            }],
            previous_requirements: [{
              requirement: "3.37.0",
              groups: [],
              file: "versions.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/aws"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "does not update requirements in the `versions.tf` file" do
        updated_file = files.find { |file| file.name == "versions.tf" }

        expect(updated_file.content).to include(
          <<~DEP
            terraform {
              required_providers {
                random = {
                  source  = "hashicorp/random"
                  version = "3.0.0"
                }

                aws = {
                  source  = "hashicorp/aws"
                  version = ">= 3.37.0, < 3.46.0"
                }
              }
            }
          DEP
        )
      end

      it "updates the aws requirement in the lockfile" do
        actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

        expect(actual_lockfile.content).to include(
          <<~DEP
            provider "registry.terraform.io/hashicorp/aws" {
              version     = "3.42.0"
              constraints = ">= 3.42.0, < 3.46.0"
          DEP
        )
      end

      it "does not update the http requirement in the lockfile" do
        actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

        expect(actual_lockfile.content).to include(
          <<~DEP
            provider "registry.terraform.io/hashicorp/random" {
              version     = "3.0.0"
              constraints = "3.0.0"
              hashes = [
                "h1:+JUEdzBH7Od9JKdMMAIJlX9v6P8jfbMR7V4/FKXLAgY=",
                "h1:grDzxfnOdFXi90FRIIwP/ZrCzirJ/SfsGBe6cE0Shg4=",
                "h1:yhHJpb4IfQQfuio7qjUXuUFTU/s+ensuEpm23A+VWz0=",
                "zh:0fcb00ff8b87dcac1b0ee10831e47e0203a6c46aafd76cb140ba2bab81f02c6b",
                "zh:123c984c0e04bad910c421028d18aa2ca4af25a153264aef747521f4e7c36a17",
                "zh:287443bc6fd7fa9a4341dec235589293cbcc6e467a042ae225fd5d161e4e68dc",
                "zh:2c1be5596dd3cca4859466885eaedf0345c8e7628503872610629e275d71b0d2",
                "zh:684a2ef6f415287944a3d966c4c8cee82c20e393e096e2f7cdcb4b2528407f6b",
                "zh:7625ccbc6ff17c2d5360ff2af7f9261c3f213765642dcd84e84ae02a3768fd51",
                "zh:9a60811ab9e6a5bfa6352fbb943bb530acb6198282a49373283a8fa3aa2b43fc",
                "zh:c73e0eaeea6c65b1cf5098b101d51a2789b054201ce7986a6d206a9e2dacaefd",
                "zh:e8f9ed41ac83dbe407de9f0206ef1148204a0d51ba240318af801ffb3ee5f578",
                "zh:fbdd0684e62563d3ac33425b0ac9439d543a3942465f4b26582bcfabcb149515",
              ]
            }
          DEP
        )
      end
    end

    context "when using a lockfile that requires access to an unreachable module" do
      let(:project_name) { "lockfile_unreachable_module" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "hashicorp/aws",
            version: "3.42.0",
            previous_version: "3.37.0",
            requirements: [{
              requirement: "3.42.0",
              groups: [],
              file: "versions.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/aws"
              }
            }],
            previous_requirements: [{
              requirement: "3.37.0",
              groups: [],
              file: "versions.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/aws"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "raises a helpful error" do
        expect { updated_dependency_files }.to raise_error(Dependabot::PrivateSourceAuthenticationFailure) do |error|
          expect(error.source).to eq("github.com/dependabot-fixtures/private-terraform-module")
        end
      end
    end

    describe "for a provider with an implicit source" do
      let(:project_name) { "provider_implicit_source" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "oci",
            version: "3.28",
            previous_version: "3.27",
            requirements: [{
              requirement: "3.28",
              groups: [],
              file: "main.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/oci"
              }
            }],
            previous_requirements: [{
              requirement: "3.27",
              groups: [],
              file: "main.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/oci"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates the requirement" do
        updated_file = updated_dependency_files.find { |file| file.name == "main.tf" }

        expect(updated_file.content).to include(
          <<~DEP
            terraform {
              required_version = ">= 0.12"

              required_providers {
                http = {
                  source = "hashicorp/http"
                  version = "2.0.0"
                }

                oci = { // When no `source` is specified, use the implied `hashicorp/oci` source address
                  version = "3.28"
                }
          DEP
        )
      end
    end

    describe "for a nested module" do
      let(:project_name) { "nested_modules" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "terraform-aws-modules/iam/aws",
            version: "4.1.0",
            previous_version: "4.0.0",
            requirements: [{
              requirement: "4.1.0",
              groups: [],
              file: "main.tf",
              source: {
                type: "registry",
                registry_hostname: "registry.terraform.io",
                module_identifier: "iam/aws"
              }
            }],
            previous_requirements: [{
              requirement: "4.0.0",
              groups: [],
              file: "main.tf",
              source: {
                type: "registry",
                registry_hostname: "registry.terraform.io",
                module_identifier: "iam/aws"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates the requirement" do
        updated_file = updated_dependency_files.find { |file| file.name == "main.tf" }

        expect(updated_file.content).to include(
          <<~DEP
            module "github_terraform" {
              source  = "terraform-aws-modules/iam/aws//modules/iam-assumable-role"
              version = "4.1.0"
            }
          DEP
        )
      end
    end

    describe "for a nested module with a v-prefix" do
      let(:project_name) { "nested_modules_with_v_prefix" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "terraform-aws-modules/iam/aws",
            version: "4.1.0",
            previous_version: "v4.0.0",
            requirements: [{
              requirement: "4.1.0",
              groups: [],
              file: "main.tf",
              source: {
                type: "registry",
                registry_hostname: "registry.terraform.io",
                module_identifier: "iam/aws"
              }
            }],
            previous_requirements: [{
              requirement: "v4.0.0",
              groups: [],
              file: "main.tf",
              source: {
                type: "registry",
                registry_hostname: "registry.terraform.io",
                module_identifier: "iam/aws"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates the requirement and drops the v-prefix" do
        updated_file = updated_dependency_files.find { |file| file.name == "main.tf" }

        expect(updated_file.content).to include(
          <<~DEP
            module "github_terraform" {
              source  = "terraform-aws-modules/iam/aws//modules/iam-assumable-role"
              version = "4.1.0"
            }
          DEP
        )
      end
    end

    describe "with a lockfile and modules that need to be installed" do
      let(:project_name) { "lockfile_with_modules" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "integrations/github",
            version: "4.12.0",
            previous_version: "4.4.0",
            requirements: [{
              requirement: "4.12.0",
              groups: [],
              file: "main.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "integrations/github"
              }
            }],
            previous_requirements: [{
              requirement: "4.4.0",
              groups: [],
              file: "main.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "integrations/github"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates the version in the lockfile" do
        lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

        expect(lockfile.content).to include(
          <<~DEP
            provider "registry.terraform.io/integrations/github" {
              version     = "4.12.0"
              constraints = "~> 4.4, <= 4.12.0"
          DEP
        )
      end
    end

    describe "when updating a module in a project with a provider lockfile" do
      let(:project_name) { "lockfile_with_modules" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "aztfmod/caf/azurerm",
            version: "5.3.10",
            previous_version: "5.1.0",
            requirements: [{
              requirement: "5.3.10",
              groups: [],
              file: "caf_module.tf",
              source: {
                type: "registry",
                registry_hostname: "registry.terraform.io",
                module_identifier: "aztfmod/caf/azurerm"
              }
            }],
            previous_requirements: [{
              requirement: "5.1.0",
              groups: [],
              file: "caf_module.tf",
              source: {
                type: "registry",
                registry_hostname: "registry.terraform.io",
                module_identifier: "aztfmod/caf/azurerm"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates the module version" do
        module_file = updated_dependency_files.find { |file| file.name == "caf_module.tf" }

        expect(module_file.content).to include(
          <<~DEP
            module "caf" {
              source  = "aztfmod/caf/azurerm"
              version = "5.3.10"
            }
          DEP
        )
      end
    end

    describe "when updating a module with a v-prefix in a project with a provider lockfile" do
      let(:project_name) { "lockfile_with_modules_with_v_prefix" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "aztfmod/caf/azurerm",
            version: "5.3.10",
            previous_version: "v5.1.0",
            requirements: [{
              requirement: "5.3.10",
              groups: [],
              file: "caf_module.tf",
              source: {
                type: "registry",
                registry_hostname: "registry.terraform.io",
                module_identifier: "aztfmod/caf/azurerm"
              }
            }],
            previous_requirements: [{
              requirement: "v5.1.0",
              groups: [],
              file: "caf_module.tf",
              source: {
                type: "registry",
                registry_hostname: "registry.terraform.io",
                module_identifier: "aztfmod/caf/azurerm"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates the module version and drops the v-prefix" do
        module_file = updated_dependency_files.find { |file| file.name == "caf_module.tf" }

        expect(module_file.content).to include(
          <<~DEP
            module "caf" {
              source  = "aztfmod/caf/azurerm"
              version = "5.3.10"
            }
          DEP
        )
      end
    end

    describe "when updating a provider with local path modules" do
      let(:project_name) { "provider_with_local_path_modules" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "hashicorp/azurerm",
            version: "2.64.0",
            previous_version: "2.63.0",
            requirements: [{
              requirement: ">= 2.48.0",
              groups: [],
              file: "providers.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/azurerm"
              }
            }],
            previous_requirements: [{
              requirement: ">= 2.48.0",
              groups: [],
              file: "providers.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/azurerm"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates the module version" do
        lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

        expect(lockfile.content).to include(
          <<~DEP
            provider "registry.terraform.io/hashicorp/azurerm" {
              version     = "2.64.0"
          DEP
        )
      end
    end

    describe "when updating provider with backend in configuration" do
      let(:project_name) { "provider_with_backend" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "hashicorp/azurerm",
            version: "2.64.0",
            previous_version: "2.63.0",
            requirements: [{
              requirement: ">= 2.48.0",
              groups: [],
              file: "providers.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/azurerm"
              }
            }],
            previous_requirements: [{
              requirement: ">= 2.48.0",
              groups: [],
              file: "providers.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/azurerm"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates the module version" do
        lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

        expect(lockfile.content).to include(
          <<~DEP
            provider "registry.terraform.io/hashicorp/azurerm" {
              version     = "2.64.0"
          DEP
        )
      end

      it "uses the selected provider version without initializing the backend" do
        original_lockfile = T.must(files.find { |file| file.name == ".terraform.lock.hcl" }).content
        override_contents = nil
        commands = []
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                             **kwargs|
          commands << command
          if command.start_with?("terraform providers lock")
            override_contents = File.read("zz_dependabot_override.tf") if File.exist?("zz_dependabot_override.tf")
            File.write(
              ".terraform.lock.hcl",
              original_lockfile.sub('version     = "2.63.0"', 'version     = "2.64.0"')
            )
            ""
          else
            original.call(command, **kwargs)
          end
        end

        updated_dependency_files

        aggregate_failures do
          expect(override_contents).to include("= 2.64.0")
          expect(commands.grep(/\Aterraform init\b/)).to be_empty
        end
      end
    end

    describe "when updating a provider with mixed case path" do
      let(:project_name) { "provider_with_mixed_case" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "mongey/confluentcloud",
            version: "0.0.11",
            previous_version: "0.0.6",
            requirements: [{
              requirement: ">= 0.0.11, < 0.0.12",
              groups: [],
              file: "providers.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "mongey/confluentcloud"
              }
            }],
            previous_requirements: [{
              requirement: ">= 0.0.6, < 0.0.12",
              groups: [],
              file: "providers.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "mongey/confluentcloud"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates the module version" do
        lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

        expect(lockfile.content).to include(
          <<~DEP
            provider "registry.terraform.io/mongey/confluentcloud" {
              version     = "0.0.11"
          DEP
        )
      end

      it "updates the manifest version constraint" do
        manifest = updated_dependency_files.find { |file| file.name == "providers.tf" }

        expect(manifest.content).to include(">= 0.0.11, < 0.0.12")
        expect(manifest.content).not_to include(">= 0.0.6, < 0.0.12")
      end
    end

    describe "when updating a provider with multiple local path modules" do
      let(:project_name) { "provider_with_multiple_local_path_modules" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "mongey/confluentcloud",
            version: "0.0.10",
            previous_version: "0.0.6",
            requirements: [{
              requirement: "0.0.10",
              groups: [],
              file: "providers.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "mongey/confluentcloud"
              }
            }, {
              requirement: "0.0.10",
              groups: [],
              file: "loader/providers.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "mongey/confluentcloud"
              }
            }, {
              requirement: "0.0.10",
              groups: [],
              file: "loader/project/providers.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "mongey/confluentcloud"
              }
            }],
            previous_requirements: [{
              requirement: "0.0.6",
              groups: [],
              file: "providers.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "mongey/confluentcloud"
              }
            }, {
              requirement: "0.0.6",
              groups: [],
              file: "loader/providers.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "mongey/confluentcloud"
              }
            }, {
              requirement: "0.0.6",
              groups: [],
              file: "loader/project/providers.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "mongey/confluentcloud"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "updates the module version across all nested providers" do
        updated_files = updated_dependency_files
        lockfile = updated_files.find { |file| file.name == ".terraform.lock.hcl" }
        provider_files = updated_files.select { |file| file.name.end_with?(".tf") }

        expect(provider_files.count).to eq(3)
        provider_files.each do |file|
          expect(file.content).to include("version = \"0.0.10\"")
        end

        expect(lockfile.content).to include(
          <<~DEP
            provider "registry.terraform.io/mongey/confluentcloud" {
              version     = "0.0.10"
          DEP
        )
      end
    end

    describe "when provider version precedes its source" do
      let(:project_name) { "provider_version_preceed" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "hashicorp/azurerm",
            version: "3.40.0",
            previous_version: "3.30.0",
            requirements: [{
              requirement: "3.40.0",
              groups: [],
              file: "providers.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/azurerm"
              }
            }],
            previous_requirements: [{
              requirement: "3.31.0",
              groups: [],
              file: "providers.tf",
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/azurerm"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      it "parses correctly and updates the module version" do
        updated_file = updated_dependency_files.find { |file| file.name == "providers.tf" }
        expect(updated_file.content).to include("version = \"3.40.0\"")
      end
    end

    context "with duplicate children modules" do
      let(:project_name) { "duplicate_child_modules" }
      let(:dependencies) do
        [
          Dependabot::Dependency.new(
            name: "origin_label",
            version: "0.4.1",
            previous_version: "0.3.7",
            requirements: [{
              requirement: nil,
              groups: [],
              file: "child_module_one/main.tf",
              source: {
                type: "git",
                url: "https://github.com/cloudposse/terraform-null-label.git",
                branch: nil,
                ref: "tags/0.4.1"
              }
            }],
            previous_requirements: [{
              requirement: nil,
              groups: [],
              file: "child_module_one/main.tf",
              source: {
                type: "git",
                url: "https://github.com/cloudposse/terraform-null-label.git",
                branch: nil,
                ref: "tags/0.3.7"
              }
            }],
            package_manager: "terraform"
          )
        ]
      end

      specify { expect(updated_dependency_files).to all(be_a(Dependabot::DependencyFile)) }
      specify { expect(updated_dependency_files.length).to eq(1) }
    end

    describe "#error_handler" do
      subject(:error_handler) { Dependabot::Terraform::FileUpdaterErrorHandler.new }

      let(:error) { instance_double(Dependabot::SharedHelpers::HelperSubprocessFailed, message: error_message) }

      context "when the error message contains no resolvable releases" do
        let(:error_message) do
          "[31m[31m╷[0m[0m
          [31m│[0m [0m[1m[31mError: [0m[0m[1mCould not retrieve providers for locking[0m
          [31m│[0m [0m
          [31m│[0m [0m[0mTerraform failed to fetch the requested providers for linux_amd64 in order
          [31m│[0m [0mto calculate their checksums: some providers could not be installed:
          [31m│[0m [0m- registry.terraform.io/firehydrant/firehydrant: no available releases
          [31m│[0m [0mmatch the given constraints 0.13.4, 0.13.5.
          [31m╵[0m[0m
          [0m[0m"
        end

        it "raises a DependencyFileNotResolvable error with the correct message" do
          expect do
            error_handler.handle_helper_subprocess_failed_error(error)
          end.to raise_error(Dependabot::DependencyFileNotResolvable)
        end
      end
    end
  end

  describe "#update_registry_declaration" do
    let(:new_req) do
      Dependabot::DependencyRequirement.create(
        {
          requirement: "~> 6.6.0",
          groups: [],
          file: "main.tf",
          source: {
            type: "provider",
            registry_hostname: "registry.terraform.io",
            module_identifier: "integrations/github"
          }
        }
      )
    end

    let(:old_req) do
      Dependabot::DependencyRequirement.create(
        {
          requirement: "~> 4.28.0",
          groups: [],
          file: "main.tf",
          source: {
            type: "provider",
            registry_hostname: "registry.terraform.io",
            module_identifier: "integrations/github"
          }
        }
      )
    end

    let(:updated_content) do
      <<~TERRAFORM
        terraform {
          required_providers {
            aws = {
              version = "~> 5.0, != 5.86.0"
              source  = "hashicorp/aws"
            }
            http = {
              version = "~> 3.0"
              source  = "hashicorp/http"
            }
            github = {
              version = "~> 4.28.0"
              source  = "integrations/github"
            }
            random = {
              version = "~> 3.6"
              source  = "hashicorp/random"
            }
          }
          required_version = "~> 1.10"
        }
      TERRAFORM
    end

    let(:expected_content) do
      <<~TERRAFORM
        terraform {
          required_providers {
            aws = {
              version = "~> 5.0, != 5.86.0"
              source  = "hashicorp/aws"
            }
            http = {
              version = "~> 3.0"
              source  = "hashicorp/http"
            }
            github = {
              version = "~> 6.6.0"
              source  = "integrations/github"
            }
            random = {
              version = "~> 3.6"
              source  = "hashicorp/random"
            }
          }
          required_version = "~> 1.10"
        }
      TERRAFORM
    end

    let(:dependencies) do
      [
        Dependabot::Dependency.new(
          name: "integrations/github",
          version: "6.6.0",
          previous_version: "4.28.0",
          requirements: [{
            requirement: "~> 6.6.0",
            groups: [],
            file: "main.tf",
            source: {
              type: "provider",
              registry_hostname: "registry.terraform.io",
              module_identifier: "integrations/github"
            }
          }],
          previous_requirements: [{
            requirement: "~> 4.28.0",
            groups: [],
            file: "main.tf",
            source: {
              type: "provider",
              registry_hostname: "registry.terraform.io",
              module_identifier: "integrations/github"
            }
          }],
          package_manager: "terraform"
        )
      ]
    end

    it "updates the registry declaration with the new requirement" do
      file_updater = described_class.new(
        dependency_files: [Dependabot::DependencyFile.new(name: "main.tf", content: updated_content)],
        dependencies: dependencies,
        credentials: []
      )
      content = updated_content.dup
      file_updater.send(:update_registry_declaration, new_req, old_req, content)
      expect(content).to include('version = "~> 6.6.0"') # New version is present
      expect(content).not_to include('version = "~> 4.28.0"') # Old version is gone
      expect(content).to eq(expected_content) # Overall structure matches expected content
    end
  end
end
