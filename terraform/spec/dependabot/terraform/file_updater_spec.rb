# typed: true
# frozen_string_literal: true

# RSpec's dynamically defined fixtures prevent strict typing across this legacy spec.

require "spec_helper"
require "base64"
require "digest"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/terraform/file_updater"
require_common_spec "file_updaters/shared_examples_for_file_updaters"

RSpec.describe Dependabot::Terraform::FileUpdater do
  extend T::Sig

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

      context "when the version requirement is unchanged" do
        let(:dependencies) do
          dependency = super().first
          requirements = [*dependency.requirements, *T.must(dependency.previous_requirements)].map do |requirement|
            requirement.merge(requirement: ">= 3.37.0, < 3.46.0")
          end
          [
            Dependabot::Dependency.new(
              **dependency.to_h.transform_keys(&:to_sym),
              requirements: requirements.first(1),
              previous_requirements: requirements.last(1)
            )
          ]
        end

        let(:fail_lock) { false }
        let(:retry_lock) { false }
        let(:existing_override) { false }
        let(:override_path) { File.join(repo_contents_path, "zz_dependabot_override.tf") }
        let(:cli_config_contents) { [] }
        let(:remote_module_constraints) { nil }
        let(:user_override_allows_selected) { false }
        let(:selected_version_incompatible) { false }
        let(:verification_lock_errors) { T.let([], T::Array[String]) }

        sig { returns(T::Array[String]) }
        def generated_override_files
          Dir.glob("*dependabot_*_override.tf") - ["zz_dependabot_override.tf"]
        end

        sig { void }
        def stub_provider_lock
          original_lockfile = files.find { |file| file.name == ".terraform.lock.hcl" }.content
          final_lock_attempts = 0
          allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                               **kwargs|
            if command.start_with?("terraform providers lock")
              config_path = kwargs.dig(:env, "TF_CLI_CONFIG_FILE")
              cli_config_contents << File.read(config_path) if config_path
              final_lock_attempts += 1 unless command.include?("-no-color")
              if (message = verification_lock_error(command, final_lock_attempts))
                raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: message, error_context: {})
              end

              simulate_provider_lock(command, final_lock_attempts, original_lockfile)
            elsif (retry_lock || verification_lock_errors.any?) && command.start_with?("terraform init")
              ""
            else
              original.call(command, **kwargs)
            end
          end
        end

        sig { params(command: String, final_lock_attempts: Integer).returns(T.nilable(String)) }
        def verification_lock_error(command, final_lock_attempts)
          return if command.include?("-no-color") || !generated_override_files.empty? || final_lock_attempts <= 1

          verification_lock_errors.shift
        end

        sig { params(command: String, final_lock_attempts: Integer, original_lockfile: String).returns(String) }
        def simulate_provider_lock(command, final_lock_attempts, original_lockfile)
          if !command.include?("-no-color") && (fail_lock || (retry_lock && final_lock_attempts == 1))
            expect(generated_override_files.length).to eq(1)
            raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
              message: retry_lock ? "run terraform init" : "provider lock failed", error_context: {}
            )
          end
          pinned = generated_override_files.any?
          if pinned
            expect(File.read(T.must(generated_override_files.first))).to include(
              'source = "registry.terraform.io/hashicorp/aws"', 'version = "= 3.42.0"'
            )
          end
          version = simulated_provider_version(command, final_lock_attempts, pinned)
          constraints = simulated_provider_constraints(pinned)
          constraints += ", 3.42.0" if pinned
          File.write(
            ".terraform.lock.hcl",
            original_lockfile
              .sub('version     = "3.37.0"', %(version     = "#{version}"))
              .sub('constraints = ">= 3.37.0, < 3.46.0"', %(constraints = "#{constraints}"))
          )
          ""
        end

        sig { params(pinned: T::Boolean).returns(String) }
        def simulated_provider_constraints(pinned)
          if remote_module_constraints && !pinned
            ">= 3.40.0, #{remote_module_constraints}"
          else
            ">= 3.37.0, < 3.46.0"
          end
        end

        sig { params(command: String, final_lock_attempts: Integer, pinned: T::Boolean).returns(String) }
        def simulated_provider_version(command, final_lock_attempts, pinned)
          return "3.42.0" if pinned
          return "3.41.0" if selected_version_incompatible && !command.include?("-no-color")
          return "3.42.0" if user_override_allows_selected && generated_override_files.empty?
          return "3.45.0" if command.include?("-no-color") || final_lock_attempts <= 1 || user_override_has_version?

          "3.42.0"
        end

        sig { returns(T::Boolean) }
        def user_override_has_version?
          Dir.glob("*override.tf").any? { |path| File.read(path).match?(/version\s*=/) }
        end

        before { stub_provider_lock }

        it "locks aws to the selected version in a lockfile-only update" do
          updated_files = updated_dependency_files
          actual_lockfile = updated_files.find { |file| file.name == ".terraform.lock.hcl" }

          expect(actual_lockfile.content).to include(
            <<~DEP
              provider "registry.terraform.io/hashicorp/aws" {
                version     = "3.42.0"
                constraints = ">= 3.37.0, < 3.46.0"
            DEP
          )
          expect(updated_files.map(&:name)).to eq([".terraform.lock.hcl"])
        end

        it "removes the temporary override after a successful update" do
          updated_dependency_files

          expect(Dir.glob(File.join(repo_contents_path, "*dependabot_*_override.tf"))).to be_empty
        end

        context "when the selected version violates the unchanged requirement" do
          let(:selected_version_incompatible) { true }
          let(:dependencies) do
            dependency = super().first
            requirements = dependency.requirements.map { |requirement| requirement.merge(requirement: "< 3.42.0") }
            [Dependabot::Dependency.new(
              **dependency.to_h.transform_keys(&:to_sym),
              requirements: requirements,
              previous_requirements: requirements
            )]
          end

          before do
            files.find { |file| file.name == "versions.tf" }
                 .content.sub!(">= 3.37.0, < 3.46.0", "< 3.42.0")
            files.find { |file| file.name == ".terraform.lock.hcl" }
                 .content.sub!(">= 3.37.0, < 3.46.0", "< 3.42.0")
          end

          it "rejects a selected version that Terraform cannot keep after removing the pin" do
            expect { updated_dependency_files }
              .to raise_error(Dependabot::DependencyFileNotResolvable, /3\.41\.0.*3\.42\.0/)
          end
        end

        context "when the final provider lock fails" do
          let(:fail_lock) { true }

          it "removes the temporary override and propagates the failure" do
            expect { updated_dependency_files }
              .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, /provider lock failed/)
            expect(Dir.glob(File.join(repo_contents_path, "*dependabot_*_override.tf"))).to be_empty
          end
        end

        context "when the provider lock needs terraform init" do
          let(:retry_lock) { true }

          before { allow(Dependabot::SharedHelpers).to receive(:reset_git_repo) }

          it "pins the selected version again on retry and removes the override" do
            actual_lockfile = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }

            expect(actual_lockfile.content).to include('version     = "3.42.0"')
            expect(Dir.glob(File.join(repo_contents_path, "*dependabot_*_override.tf"))).to be_empty
          end
        end

        context "when validating the selected version" do
          let(:existing_override) { true }
          let(:override_contents) do
            <<~TF
              terraform {
                required_providers {
                  aws = {
                    version = "= 3.45.0"
                  }
                }
              }
            TF
          end

          before do
            allow(Dependabot::SharedHelpers).to receive(:reset_git_repo)
            File.write(override_path, override_contents)
          end

          it "classifies a provider constraint error from the verification lock" do
            verification_lock_errors << "Provider constraints do not match the selected version"

            expect { updated_dependency_files }
              .to raise_error(Dependabot::DependencyFileNotResolvable, /constraints do not match/)
          end

          it "classifies a provider constraint error after retrying terraform init" do
            verification_lock_errors.push(
              "terraform init required before locking",
              "Provider constraints do not match the selected version"
            )

            expect { updated_dependency_files }
              .to raise_error(Dependabot::DependencyFileNotResolvable, /constraints do not match/)
            expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
              .with("terraform init -backend=false -input=false -no-color", env: anything).once
          end
        end

        context "when the override already exists" do
          let(:existing_override) { true }
          let(:override_contents) { "# User override\n" }

          before do
            allow(Dependabot::SharedHelpers).to receive(:reset_git_repo)
            File.write(override_path, override_contents)
          end

          it "preserves the user override" do
            updated_dependency_files

            expect(File.read(override_path)).to eq(override_contents)
          end
        end

        context "with provider override edge cases" do
          let(:user_override_name) { nil }
          let(:provider_local_name) { "aws" }
          let(:remove_constraints) { false }
          let(:user_override_content) { "# User override\n" }
          let(:lock_commands) { [] }

          sig { params(file: String).returns(Dependabot::Dependency) }
          def lockfile_provider_dependency(file:)
            requirement = {
              requirement: ">= 3.37.0, < 3.46.0",
              groups: [],
              file: file,
              source: {
                type: "provider",
                registry_hostname: "registry.terraform.io",
                module_identifier: "hashicorp/aws"
              }
            }
            Dependabot::Dependency.new(
              name: "hashicorp/aws",
              version: "3.42.0",
              previous_version: "3.37.0",
              requirements: [requirement],
              previous_requirements: [requirement],
              package_manager: "terraform"
            )
          end

          before do
            allow(Dependabot::SharedHelpers).to receive(:reset_git_repo)
            if provider_local_name != "aws"
              manifest = files.find { |file| file.name == "versions.tf" }
              manifest.content.sub!("    aws = {", "    #{provider_local_name} = {")
              File.write(File.join(repo_contents_path, "versions.tf"), manifest.content)
            end
            original_lockfile = files.find { |file| file.name == ".terraform.lock.hcl" }.content
            original_lockfile.sub!(/^  constraints = ">= 3\.37\.0, < 3\.46\.0"\n/, "") if remove_constraints
            File.write(File.join(repo_contents_path, user_override_name), user_override_content) if user_override_name

            lock_attempts = 0
            allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                                 **kwargs|
              if command.start_with?("terraform providers lock")
                config_path = kwargs.dig(:env, "TF_CLI_CONFIG_FILE")
                cli_config_contents << File.read(config_path) if config_path
                if command.include?("-no-color")
                  File.write(".terraform.lock.hcl", original_lockfile)
                else
                  lock_attempts += 1
                  lock_commands << command
                  declarations = Dir.glob("*override.tf").filter_map do |path|
                    File.read(path).match(/#{Regexp.escape(provider_local_name)}\s*=\s*\{[^}]*version\s*=\s*"([^"]+)"/m)
                  end
                  selected = declarations.last&.captures&.first
                  user_override_version = if user_override_name
                                            File.read(user_override_name)
                                                .match(/version\s*=\s*"([^"]+)"/)&.captures&.first
                                          end
                  verified_lock = lock_attempts > 1 && user_override_version.nil?
                  version = if selected == "= 3.42.0" || verified_lock ||
                               (user_override_allows_selected && generated_override_files.empty?)
                              "3.42.0"
                            else
                              "3.45.0"
                            end
                  constraints = if selected.nil? &&
                                   dependencies.first.requirements != dependencies.first.previous_requirements
                                  updated_constraint = dependencies.first.requirements.first[:requirement]
                                  [updated_constraint, remote_module_constraints].compact.join(", ")
                                else
                                  selected || ">= 3.37.0, < 3.46.0"
                                end
                  lockfile_content = original_lockfile.sub('version     = "3.37.0"', %(version     = "#{version}"))
                  lockfile_content.sub!(/^  constraints = ".*"\n/, "")
                  lockfile_content.sub!(/(version     = "#{version}"\n)/, "\\1  constraints = \"#{constraints}\"\n")
                  File.write(".terraform.lock.hcl", lockfile_content)
                end
                ""
              else
                original.call(command, **kwargs)
              end
            end
          end

          context "when the requirement is widened" do
            let(:dependencies) do
              dependency = super().first
              requirements = dependency.requirements.map do |requirement|
                requirement.merge(requirement: "~> 3.42")
              end
              [
                Dependabot::Dependency.new(
                  **dependency.to_h.transform_keys(&:to_sym),
                  requirements: requirements
                )
              ]
            end

            it "pins the selected version and records the updated requirement" do
              lock = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }.content

              expect(lock).to include('version     = "3.42.0"')
              expect(lock).to include('constraints = "~> 3.42"')
            end

            context "with a user override" do
              let(:user_override_name) { "custom_override.tf" }

              it "reuses the verification lock to obtain the updated constraints" do
                updated_dependency_files

                expect(lock_commands.length).to eq(2)
              end
            end
          end

          context "when the provider source uses a one-part address" do
            before do
              manifest = files.find { |file| file.name == "versions.tf" }
              manifest.content.sub!('source  = "hashicorp/aws"', 'source  = "aws"')
              allow(Open3).to receive(:capture3).and_wrap_original do |original, *args, **kwargs|
                if args.first.to_s.include?("< tmp.tf")
                  parsed_hcl = if File.read("tmp.tf").include?("required_providers")
                                 providers = {
                                   "aws" => { "source" => "aws", "version" => ">= 3.37.0" },
                                   "random" => { "source" => "hashicorp/random", "version" => "3.0.0" }
                                 }
                                 JSON.generate("terraform" => [{ "required_providers" => [providers] }])
                               else
                                 "{}"
                               end
                  [parsed_hcl, "", instance_double(Process::Status, success?: true)]
                else
                  original.call(*args, **kwargs)
                end
              end
            end

            it "uses the direct provider installation path for the target during lock generation" do
              updated_dependency_files

              expect(cli_config_contents).not_to be_empty
              expect(cli_config_contents.join).to include("registry.terraform.io/hashicorp/random")
              expect(cli_config_contents.join).not_to include('"aws" =')
              expect(cli_config_contents.join).not_to include("registry.terraform.io/hashicorp/aws")
            end
          end

          context "when a local child module adds provider constraints" do
            let(:remote_module_constraints) { "< 5.0, != 3.43.0" }
            let(:files) do
              [
                *super(),
                Dependabot::DependencyFile.new(
                  name: "modules/child/providers.tf",
                  support_file: true,
                  content: <<~HCL
                    terraform {
                      required_providers {
                        child_aws = {
                          source = "hashicorp/aws"
                          version = "< 5.0, != 3.43.0"
                        }
                      }
                    }
                  HCL
                )
              ]
            end
            let(:dependencies) do
              dependency = super().first
              requirement = dependency.requirements.first.merge(requirement: ">= 3.40.0")
              [
                Dependabot::Dependency.new(
                  **dependency.to_h.transform_keys(&:to_sym),
                  requirements: [requirement]
                )
              ]
            end

            it "preserves constraints from both the root and child modules" do
              lock = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }.content

              expect(lock).to include('constraints = ">= 3.40.0, < 5.0, != 3.43.0"')
            end
          end

          context "when a remote module adds provider constraints" do
            let(:remote_module_constraints) { "< 5.0, != 3.43.0" }
            let(:dependencies) do
              dependency = super().first
              requirement = dependency.requirements.first.merge(requirement: ">= 3.40.0")
              [Dependabot::Dependency.new(**dependency.to_h.transform_keys(&:to_sym), requirements: [requirement])]
            end

            it "retains Terraform's combined constraints after removing the temporary override" do
              lock = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }.content

              expect(cli_config_contents).not_to be_empty
              expect(lock).to include('constraints = ">= 3.40.0, < 5.0, != 3.43.0"')
            end
          end

          context "when checking the generated override with Terraform" do
            let(:terraform_cli_output) { [] }

            let(:files) do
              project_files = super()
              manifest = project_files.find { |file| file.name == "versions.tf" }.dup
              manifest.content = <<~HCL
                terraform {
                  required_providers {
                    aws = {
                      source = "hashicorp/aws"
                      version = ">= 3.37.0, < 3.46.0"
                    }
                  }
                }
              HCL
              main = project_files.find { |file| file.name == "main.tf" }.dup
              main.content = ""
              lockfile = project_files.find { |file| file.name == ".terraform.lock.hcl" }.dup
              lockfile.content = lockfile.content.match(
                %r{provider "registry\.terraform\.io/hashicorp/aws" \{.*?^\}}m
              ).to_s + "\n"
              [manifest, main, lockfile]
            end

            before do
              manifest_content = files.find { |file| file.name == "versions.tf" }.content
              FileUtils.mkdir_p(repo_contents_path)
              allow(Dependabot::SharedHelpers).to receive(:reset_git_repo) do
                File.write(File.join(repo_contents_path, "versions.tf"), manifest_content)
                File.write(File.join(repo_contents_path, "main.tf"), "")
              end

              provider_directory = File.join(
                repo_contents_path,
                ".terraform/providers/registry.terraform.io/hashicorp/aws/3.42.0/linux_amd64"
              )
              FileUtils.mkdir_p(provider_directory)
              package_name = "terraform-provider-aws_v3.42.0"
              package_content = "placeholder provider binary"
              File.write(File.join(provider_directory, package_name), package_content)
              package_hash = Digest::SHA256.hexdigest(package_content)
              directory_hash = Base64.strict_encode64(
                Digest::SHA256.digest("#{package_hash}  #{package_name}\n")
              )

              original_lockfile = files.find { |file| file.name == ".terraform.lock.hcl" }.content
              allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                                   **kwargs|
                if command.start_with?("terraform providers lock") && command.include?("-no-color")
                  File.write(".terraform.lock.hcl", original_lockfile)
                  ""
                elsif command.start_with?("terraform providers lock")
                  File.write(
                    ".terraform.lock.hcl",
                    <<~HCL
                      provider "registry.terraform.io/hashicorp/aws" {
                        version = "3.42.0"
                        constraints = ">= 3.37.0, 3.42.0"
                        hashes = ["h1:#{directory_hash}"]
                      }
                    HCL
                  )
                  terraform_cli_output << original.call("terraform providers -no-color", **kwargs)
                  ""
                else
                  original.call(command, **kwargs)
                end
              end
            end

            it "loads the lockfile with the selected version and removes the temporary override" do
              updated_files = updated_dependency_files
              updated_lockfile = updated_files.find { |file| file.name == ".terraform.lock.hcl" }

              expect(terraform_cli_output.join).to include(
                "provider[registry.terraform.io/hashicorp/aws] 3.42.0"
              )
              expect(updated_lockfile.content).to include('version = "3.42.0"')
              expect(Dir.glob(File.join(repo_contents_path, "*dependabot_*_override.tf"))).to be_empty
            end
          end

          context "when the previous generated filename already exists" do
            let(:user_override_name) { "zz_dependabot_override.tf" }

            it "selects the desired version without modifying the existing file" do
              lock = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }.content

              expect(lock).to include('version     = "3.42.0"')
              expect(File.read(File.join(repo_contents_path, user_override_name))).to eq(user_override_content)
            end
          end

          context "when the original lock entry has no constraints" do
            let(:remove_constraints) { true }

            it "omits temporary constraints from the updated entry" do
              lock = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }.content
              aws_entry = lock.match(/provider "registry\.terraform\.io\/hashicorp\/aws" \{[^}]*\}/m).to_s

              expect(aws_entry).to include('version     = "3.42.0"')
              expect(aws_entry).not_to include("constraints")
            end
          end

          context "when the provider has an aliased local name" do
            let(:provider_local_name) { "mycorp-http" }
            let(:dependencies) do
              dependency = super().first
              requirements = dependency.requirements.map do |requirement|
                requirement.merge(
                  source: {
                    type: "provider",
                    registry_hostname: "registry.terraform.io",
                    module_identifier: "mycorp/http"
                  }
                )
              end
              [Dependabot::Dependency.new(
                **dependency.to_h.transform_keys(&:to_sym),
                name: "mycorp/http",
                requirements: requirements,
                previous_requirements: requirements
              )]
            end

            before do
              manifest = files.find { |file| file.name == "versions.tf" }
              manifest.content.sub!("hashicorp/aws", "mycorp/http")
              File.write(File.join(repo_contents_path, "versions.tf"), manifest.content)
              files.find { |file| file.name == ".terraform.lock.hcl" }
                   .content.sub!("registry.terraform.io/hashicorp/aws", "registry.terraform.io/mycorp/http")
            end

            it "pins the provider under its declared local name" do
              lock = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }.content

              expect(lock).to include('version     = "3.42.0"')
            end
          end

          context "when a later override declares a different version" do
            let(:user_override_name) { "zzz_override.tf" }
            let(:user_override_content) do
              <<~HCL
                terraform {
                  required_providers {
                    aws = {
                      version = "3.45.0"
                    }
                  }
                }
              HCL
            end

            it "raises when the selected version conflicts with the later override" do
              expect { updated_dependency_files }
                .to raise_error(Dependabot::DependencyFileNotResolvable)
              expect(File.read(File.join(repo_contents_path, user_override_name))).to eq(user_override_content)
            end
          end

          context "when an override still sorts after the generated file" do
            let(:user_override_name) { "zzzzz_override.tf" }
            let(:user_override_allows_selected) { true }
            let(:user_override_content) do
              <<~HCL
                terraform {
                  required_providers {
                    aws = {
                      version = ">= 3.42.0, < 3.46.0"
                    }
                  }
                }
              HCL
            end

            context "when an existing override has a long name" do
              let(:user_override_name) { "#{'z' * 240}_override.tf" }

              it "pins the selected version with a later, bounded filename" do
                lock = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }.content

                expect(lock).to include('version     = "3.42.0"')
                expect(File.read(File.join(repo_contents_path, user_override_name))).to eq(user_override_content)
              end
            end

            it "pins the selected version after the user override and removes the generated override" do
              lock = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }.content

              expect(lock).to include('version     = "3.42.0"')
              expect(Dir.glob(File.join(repo_contents_path, "*dependabot_*_override.tf"))).to be_empty
              expect(File.read(File.join(repo_contents_path, user_override_name))).to eq(user_override_content)
            end
          end

          context "when a later override excludes the selected version" do
            let(:user_override_name) { "zzz_override.tf" }
            let(:user_override_content) do
              <<~HCL
                terraform {
                  required_providers {
                    aws = {
                      version = "<= 3.41.0"
                    }
                  }
                }
              HCL
            end

            it "raises rather than returning a lockfile that Terraform will reject" do
              expect { updated_dependency_files }
                .to raise_error(Dependabot::DependencyFileNotResolvable)
            end
          end

          context "when the source contains only a provider name" do
            let(:generated_override_contents) { [] }

            let(:files) do
              project_files = super()
              manifest = project_files.find { |file| file.name == "versions.tf" }.dup
              manifest.content = <<~HCL
                terraform {
                  required_providers {
                    aws = {
                      source = "random"
                      version = ">= 3.37.0, < 3.46.0"
                    }
                  }
                }
              HCL
              lockfile = project_files.find { |file| file.name == ".terraform.lock.hcl" }.dup
              lockfile.content = lockfile.content.match(
                %r{provider "registry\.terraform\.io/hashicorp/aws" \{.*?^\}}m
              ).to_s.gsub("registry.terraform.io/hashicorp/aws", "registry.terraform.io/hashicorp/random") + "\n"
              [manifest, lockfile]
            end

            let(:dependencies) do
              dependency = super().first
              requirement = dependency.requirements.first.merge(
                source: {
                  type: "provider",
                  registry_hostname: "registry.terraform.io",
                  module_identifier: "hashicorp/random"
                }
              )
              [Dependabot::Dependency.new(
                **dependency.to_h.transform_keys(&:to_sym),
                name: "hashicorp/random",
                requirements: [requirement],
                previous_requirements: [requirement]
              )]
            end

            before do
              lockfile = files.find { |file| file.name == ".terraform.lock.hcl" }
              allow(Dependabot::SharedHelpers).to receive(:reset_git_repo)
              allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                                   **kwargs|
                if command.start_with?("terraform providers lock")
                  if command.include?("-no-color")
                    File.write(".terraform.lock.hcl", lockfile.content)
                  else
                    generated_override_contents.concat(
                      generated_override_files.map { |path| File.read(path) }
                    )
                    File.write(
                      ".terraform.lock.hcl",
                      lockfile.content.sub('version     = "3.37.0"', 'version     = "3.42.0"')
                    )
                  end
                  ""
                else
                  original.call(command, **kwargs)
                end
              end
            end

            it "pins the provider using the inferred hashicorp namespace" do
              lock = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }.content
              expect(lock).to include('version     = "3.42.0"')
              expect(generated_override_contents.join).to include(
                'source = "registry.terraform.io/hashicorp/random"', 'version = "= 3.42.0"'
              )
            end
          end

          context "when architecture lookup has no matching releases" do
            before do
              allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                                   **kwargs|
                if command.start_with?("terraform providers lock") && command.include?("-no-color")
                  raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                    message: "Could not retrieve providers for locking: no available releases match constraints",
                    error_context: {}
                  )
                end
                original.call(command, **kwargs)
              end
            end

            it "converts the helper error to a dependency file error" do
              expect { updated_dependency_files }
                .to raise_error(Dependabot::DependencyFileNotResolvable, /no matching constraints found/)
            end
          end

          context "when the source uses its implicit default" do
            let(:generated_override_contents) { [] }

            before do
              manifest = files.find { |file| file.name == "versions.tf" }
              manifest.content.sub!('source  = "hashicorp/aws"', "")
              File.write(File.join(repo_contents_path, "versions.tf"), manifest.content)
              allow(Dependabot::SharedHelpers).to receive(:reset_git_repo)
              allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_wrap_original do |original, command,
                                                                                                   **kwargs|
                if command.start_with?("terraform providers lock")
                  if command.include?("-no-color")
                    File.write(".terraform.lock.hcl", files.find { |file| file.name == ".terraform.lock.hcl" }.content)
                  else
                    generated_override_contents.concat(
                      generated_override_files.map { |path| File.read(path) }
                    )
                    lockfile_content = files.find { |file| file.name == ".terraform.lock.hcl" }.content
                    File.write(
                      ".terraform.lock.hcl",
                      lockfile_content.sub('version     = "3.37.0"', 'version     = "3.42.0"')
                    )
                  end
                  ""
                else
                  original.call(command, **kwargs)
                end
              end
            end

            it "pins the provider using the inferred hashicorp source" do
              lock = updated_dependency_files.find { |file| file.name == ".terraform.lock.hcl" }.content
              expect(lock).to include('version     = "3.42.0"')
              expect(generated_override_contents.join).to include('source = "registry.terraform.io/hashicorp/aws"')
              expect(generated_override_contents.join).to include('version = "= 3.42.0"')
            end
          end

          context "when the provider is declared only in a local child module" do
            let(:files) do
              base_files = super()
              [
                Dependabot::DependencyFile.new(
                  name: "main.tf",
                  content: <<~HCL
                    module "child" {
                      source = "./modules/child"
                    }
                  HCL
                ),
                Dependabot::DependencyFile.new(
                  name: "modules/child/providers.tf",
                  support_file: true,
                  content: <<~HCL
                    terraform {
                      required_providers {
                        aws = {
                          source = "hashicorp/aws"
                          version = ">= 3.0"
                        }
                      }
                    }
                  HCL
                ),
                base_files.find { |file| file.name == ".terraform.lock.hcl" }
              ]
            end
            let(:dependencies) do
              [lockfile_provider_dependency(file: "modules/child/providers.tf")]
            end

            it "rejects a resolved version that differs from the selected version" do
              expect { updated_dependency_files }
                .to raise_error(Dependabot::DependencyFileNotResolvable, /3\.45\.0.*3\.42\.0/)
            end
          end

          context "when the same source has multiple root local names" do
            let(:files) do
              manifest = super().find { |file| file.name == "versions.tf" }.dup
              manifest.content = <<~HCL
                terraform {
                  required_providers {
                    random = {
                      source = "hashicorp/random"
                      version = "3.0.0"
                    }
                    aws = {
                      source = "hashicorp/aws"
                      version = ">= 3.0"
                    }
                    mycorp_aws = {
                      source = "hashicorp/aws"
                      version = ">= 3.0"
                    }
                  }
                }
              HCL
              [manifest, *super().reject { |file| file.name == "versions.tf" }]
            end

            it "rejects a resolved version that differs from the selected version" do
              expect { updated_dependency_files }
                .to raise_error(Dependabot::DependencyFileNotResolvable, /3\.45\.0.*3\.42\.0/)
            end
          end
        end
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

      it "locks the target provider to the selected version despite the unresolvable provider" do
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

      it "locks the aws provider to the selected version" do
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

      let(:error_message) { "" }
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
