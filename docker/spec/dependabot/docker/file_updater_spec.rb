# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/source"
require "dependabot/docker/file_updater"
require_common_spec "file_updaters/shared_examples_for_file_updaters"

RSpec.describe Dependabot::Docker::FileUpdater do
  let(:helm_dependency) do
    Dependabot::Dependency.new(
      name: "nginx",
      version: "1.14.3",
      previous_version: "1.14.2",
      requirements: [{
        requirement: nil,
        groups: [],
        file: "values.yaml",
        source: { registry: "registry.example.com", tag: "1.14.3" }
      }],
      previous_requirements: [{
        requirement: nil,
        groups: [],
        file: "values.yaml",
        source: { registry: "registry.example.com", tag: "1.14.2" }
      }],
      package_manager: "docker"
    )
  end
  let(:helmfile_body) { fixture("helm", "yaml", "values.yaml") }
  let(:helmfile) do
    Dependabot::DependencyFile.new(
      content: helmfile_body,
      name: "values.yaml"
    )
  end
  let(:credentials) do
    [{
      "type" => "git_source",
      "host" => "github.com",
      "username" => "x-access-token",
      "password" => "token"
    }]
  end
  let(:helm_files) { [helmfile] }
  let(:helm_updater) do
    described_class.new(
      dependency_files: helm_files,
      dependencies: [helm_dependency],
      credentials: credentials
    )
  end
  let(:yaml_dependency) do
    Dependabot::Dependency.new(
      name: "ubuntu",
      version: "17.10",
      previous_version: "17.04",
      requirements: [{
        requirement: nil,
        groups: [],
        file: "multiple.yaml",
        source: { tag: "17.10" }
      }],
      previous_requirements: [{
        requirement: nil,
        groups: [],
        file: "multiple.yaml",
        source: { tag: "17.04" }
      }],
      package_manager: "docker"
    )
  end
  let(:podfile_body) { fixture("kubernetes", "yaml", "multiple.yaml") }
  let(:podfile) do
    Dependabot::DependencyFile.new(
      content: podfile_body,
      name: "multiple.yaml"
    )
  end
  let(:credentials) do
    [{
      "type" => "git_source",
      "host" => "github.com",
      "username" => "x-access-token",
      "password" => "token"
    }]
  end
  let(:yaml_files) { [podfile] }
  let(:yaml_updater) do
    described_class.new(
      dependency_files: yaml_files,
      dependencies: [yaml_dependency],
      credentials: credentials
    )
  end
  let(:dependency) do
    Dependabot::Dependency.new(
      name: "ubuntu",
      version: "17.10",
      previous_version: "17.04",
      requirements: [{
        requirement: nil,
        groups: [],
        file: "Dockerfile",
        source: { tag: "17.10" }
      }],
      previous_requirements: [{
        requirement: nil,
        groups: [],
        file: "Dockerfile",
        source: { tag: "17.04" }
      }],
      package_manager: "docker"
    )
  end
  let(:dockerfile_body) { fixture("docker", "dockerfiles", "multiple") }
  let(:dockerfile) do
    Dependabot::DependencyFile.new(
      content: dockerfile_body,
      name: "Dockerfile"
    )
  end
  let(:credentials) do
    [{
      "type" => "git_source",
      "host" => "github.com",
      "username" => "x-access-token",
      "password" => "token"
    }]
  end
  let(:files) { [dockerfile] }
  let(:updater) do
    described_class.new(
      dependency_files: files,
      dependencies: [dependency],
      credentials: credentials
    )
  end

  describe "#updated_dependency_files" do
    subject(:updated_files) { updater.updated_dependency_files }

    it "returns DependencyFile objects" do
      updated_files.each { |f| expect(f).to be_a(Dependabot::DependencyFile) }
    end

    its(:length) { is_expected.to eq(1) }

    context "when no dependency file has a changed requirement" do
      let(:files) { [Dependabot::DependencyFile.new(content: dockerfile_body, name: "Dockerfile.dev")] }

      it "raises with error report context attached" do
        expect { updated_files }.to raise_error(RuntimeError, "No files changed!") do |error|
          expect(Dependabot::ErrorReportContext.build(error: error)).to eq(
            "dependency-names" => ["ubuntu"],
            "dependency-files" => ["Dockerfile.dev"]
          )
        end
      end
    end

    describe "the updated Dockerfile" do
      subject(:updated_dockerfile) do
        updated_files.find { |f| f.name == "Dockerfile" }
      end

      its(:content) { is_expected.to include "FROM ubuntu:17.10\n" }
      its(:content) { is_expected.to include "FROM python:3.6.3\n" }
      its(:content) { is_expected.to include "RUN apt-get update" }
    end

    context "when nested source keys are strings" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "ubuntu",
          version: "17.10",
          previous_version: "17.04",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { "tag" => "17.10" }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { "tag" => "17.04" }
          }],
          package_manager: "docker"
        )
      end

      it "updates the image tag" do
        expect(updated_files.find { |f| f.name == "Dockerfile" }&.content)
          .to include("FROM ubuntu:17.10\n")
      end
    end

    context "when the old tag is a prefix of the new tag" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "python",
          version: "3.6.30",
          previous_version: "3.6.3",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "3.6.30" }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "3.6.3" }
          }],
          package_manager: "docker"
        )
      end

      describe "the updated Dockerfile" do
        subject(:updated_dockerfile) do
          updated_files.find { |f| f.name == "Dockerfile" }
        end

        its(:content) { is_expected.to include "FROM ubuntu:17.04\n" }
        its(:content) { is_expected.to include "FROM python:3.6.30\n" }
        its(:content) { is_expected.to include "RUN apt-get update" }
      end
    end

    context "when multiple identical lines need to be updated" do
      let(:dockerfile_body) do
        fixture("docker", "dockerfiles", "multiple_identical")
      end
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "node",
          version: "10.9-alpine",
          previous_version: "10-alpine",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "10.9-alpine" }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "10-alpine" }
          }],
          package_manager: "docker"
        )
      end

      describe "the updated Dockerfile" do
        subject(:updated_dockerfile) do
          updated_files.find { |f| f.name == "Dockerfile" }
        end

        its(:content) { is_expected.to include "FROM node:10.9-alpine AS" }
        its(:content) { is_expected.to include "FROM node:10.9-alpine\n" }
        its(:content) { is_expected.to include "RUN apk add" }
      end
    end

    context "when multiple identical named dependencies with different tags" do
      let(:dockerfile_body) do
        fixture("docker", "dockerfiles", "multi_stage_different_tags")
      end
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "node",
          version: "10.9.4-alpine",
          previous_version: "10.9.2-alpine",
          requirements: [
            {
              requirement: nil,
              groups: [],
              file: "Dockerfile",
              source: { tag: "10.9.4-alpine" }
            },
            {
              requirement: nil,
              groups: [],
              file: "Dockerfile",
              source: { tag: "10.9.4-alpine" }
            }
          ],
          previous_requirements: [
            {
              requirement: nil,
              groups: [],
              file: "Dockerfile",
              source: { tag: "10.9.2-alpine" }
            },
            {
              requirement: nil,
              groups: [],
              file: "Dockerfile",
              source: { tag: "10.9.3-alpine" }
            }
          ],
          package_manager: "docker"
        )
      end

      describe "the updated Dockerfile" do
        subject(:updated_dockerfile) do
          updated_files.find { |f| f.name == "Dockerfile" }
        end

        its(:content) { is_expected.to include "FROM node:10.9.4-alpine AS" }
        its(:content) { is_expected.to include "FROM node:10.9.4-alpine\n" }
        its(:content) { is_expected.to include "RUN apk add" }
      end
    end

    context "when multiple identical named dependencies with same tag, but different variants" do
      let(:dockerfile_body) do
        fixture("docker", "dockerfiles", "multi_stage_different_variants")
      end
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "python",
          version: "3.10.6",
          previous_version: "3.10.5",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "3.10.6" }
          }, {
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "3.10.6-slim" }
          }],
          previous_requirements: [
            {
              requirement: nil,
              groups: [],
              file: "Dockerfile",
              source: { tag: "3.10.5" }
            },
            {
              requirement: nil,
              groups: [],
              file: "Dockerfile",
              source: { tag: "3.10.5-slim" }
            }
          ],
          package_manager: "docker"
        )
      end

      describe "the updated Dockerfile" do
        subject(:updated_dockerfile) do
          updated_files.find { |f| f.name == "Dockerfile" }
        end

        its(:content) { is_expected.to include "FROM python:3.10.6 AS base\n" }
        its(:content) { is_expected.to include "FROM python:3.10.6-slim AS production\n" }
        its(:content) { is_expected.to include "ENV PIP_NO_CACHE_DIR=off \\\n" }
      end
    end

    context "when multiple identical named dependencies with same tag, but different variants with digests" do
      let(:dockerfile_body) do
        fixture("docker", "dockerfiles", "multi_stage_different_variants_with_digests")
      end
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "python",
          version: "3.10.6",
          previous_version: "3.10.5",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: {
              tag: "3.10.6",
              digest: "8d1f943ceaaf3b3ce05df5c0926e7958836b048b70" \
                      "0176bf9c56d8f37ac13fca"
            }
          }, {
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: {
              tag: "3.10.6-slim",
              digest: "c8ef926b002a8371fff6b4f40142dcc6d6f7e217f7" \
                      "afce2c2d1ed2e6c28e2b7c"
            }
          }],
          previous_requirements: [
            {
              requirement: nil,
              groups: [],
              file: "Dockerfile",
              source: {
                tag: "3.10.5",
                digest: "bdf0079de4094afdb26b94d9f89b716499436282c9" \
                        "72461d945a87899c015c23"
              }
            },
            {
              requirement: nil,
              groups: [],
              file: "Dockerfile",
              source: {
                tag: "3.10.5-slim",
                digest: "bdf0079de4094afdb26b94d9f89b716499436282c9" \
                        "72461d945a87899c015c23"
              }
            }
          ],
          package_manager: "docker"
        )
      end

      describe "the updated Dockerfile" do
        subject(:updated_dockerfile) do
          updated_files.find { |f| f.name == "Dockerfile" }
        end

        its(:content) do
          is_expected.to include "FROM python:3.10.6@sha256:8d1f943ceaaf3b3ce05df5c0926e7958836b048b" \
                                 "700176bf9c56d8f37ac13fca AS base\n"
        end

        its(:content) do
          is_expected.to include "FROM python:3.10.6-slim@sha256:c8ef926b002a8371fff6b4f40142dcc6d6f" \
                                 "7e217f7afce2c2d1ed2e6c28e2b7c AS production\n"
        end

        its(:content) { is_expected.to include "ENV PIP_NO_CACHE_DIR=off \\\n" }
      end
    end

    context "when adding a digest to a tag-only image (digest pinning)" do
      let(:dockerfile_body) { fixture("docker", "dockerfiles", "multiple") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "ubuntu",
          version: "17.10",
          previous_version: "17.04",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: {
              tag: "17.10",
              digest: "3ea1ca1aa8483a38081750953ad75046e6cc9f6b86" \
                      "ca97eba880ebf600d68608"
            }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "17.04" }
          }],
          package_manager: "docker"
        )
      end

      describe "the updated Dockerfile" do
        subject(:updated_dockerfile) do
          updated_files.find { |f| f.name == "Dockerfile" }
        end

        its(:content) do
          is_expected.to include "FROM ubuntu:17.10@sha256:3ea1ca1aa8483a38081750953ad75046e6cc9f6b86" \
                                 "ca97eba880ebf600d68608\n"
        end

        its(:content) { is_expected.to include "FROM python:3.6.3\n" }
        its(:content) { is_expected.to include "RUN apt-get update" }
      end
    end

    context "when the dependency has a namespace" do
      let(:dockerfile_body) { fixture("docker", "dockerfiles", "namespace") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "my-fork/ubuntu",
          version: "17.10",
          previous_version: "17.04",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "17.10" }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "17.04" }
          }],
          package_manager: "docker"
        )
      end

      its(:length) { is_expected.to eq(1) }

      describe "the updated Dockerfile" do
        subject(:updated_dockerfile) do
          updated_files.find { |f| f.name == "Dockerfile" }
        end

        its(:content) { is_expected.to include "FROM my-fork/ubuntu:17.10\n" }
        its(:content) { is_expected.to include "RUN apt-get update" }
      end
    end

    context "when the dependency is from a private registry" do
      let(:dockerfile_body) { fixture("docker", "dockerfiles", "private_tag") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "myreg/ubuntu",
          version: "17.10",
          previous_version: "17.04",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: {
              registry: "registry-host.io:5000",
              tag: "17.10"
            }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: {
              registry: "registry-host.io:5000",
              tag: "17.04"
            }
          }],
          package_manager: "docker"
        )
      end

      its(:length) { is_expected.to eq(1) }

      describe "the updated Dockerfile" do
        subject(:updated_dockerfile) do
          updated_files.find { |f| f.name == "Dockerfile" }
        end

        its(:content) do
          is_expected
            .to include("FROM registry-host.io:5000/myreg/ubuntu:17.10\n")
        end

        its(:content) { is_expected.to include "RUN apt-get update" }
      end
    end

    context "when the dependency is Dockerfile using the v1 API" do
      let(:dockerfile_body) { fixture("docker", "dockerfiles", "v1_tag") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "myreg/ubuntu",
          version: "17.10",
          previous_version: "17.04",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "17.10" }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "17.04" }
          }],
          package_manager: "docker"
        )
      end

      its(:length) { is_expected.to eq(1) }

      describe "the updated Dockerfile" do
        subject(:updated_dockerfile) do
          updated_files.find { |f| f.name == "Dockerfile" }
        end

        its(:content) do
          is_expected
            .to include("FROM docker.io/myreg/ubuntu:17.10\n")
        end

        its(:content) { is_expected.to include "RUN apt-get update" }
      end
    end

    context "when the dependency has a digest" do
      let(:dockerfile_body) { fixture("docker", "dockerfiles", "digest") }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "ubuntu",
          version: "17.10",
          previous_version: "12.04.5",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: {
              # corresponds to the tag "17.10"
              digest: "3ea1ca1aa8483a38081750953ad75046e6cc9f6b86" \
                      "ca97eba880ebf600d68608"
            }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: {
              # corresponds to the tag "12.04.5"
              digest: "18305429afa14ea462f810146ba44d4363ae76e4c8" \
                      "dfc38288cf73aa07485005"
            }
          }],
          package_manager: "docker"
        )
      end

      its(:length) { is_expected.to eq(1) }

      describe "the updated Dockerfile" do
        subject(:updated_dockerfile) do
          updated_files.find { |f| f.name == "Dockerfile" }
        end

        its(:content) { is_expected.to include "FROM ubuntu@sha256:3ea1ca1aa" }
        its(:content) { is_expected.to include "RUN apt-get update" }

        context "when the dockerfile has a tag as well as a digest" do
          let(:dockerfile_body) do
            fixture("docker", "dockerfiles", "digest_and_tag")
          end

          let(:dependency) do
            Dependabot::Dependency.new(
              name: "ubuntu",
              version: "17.10",
              previous_version: "12.04.5",
              requirements: [{
                requirement: nil,
                groups: [],
                file: "Dockerfile",
                source: {
                  tag: "17.10",
                  digest: "3ea1ca1aa8483a38081750953ad75046e6cc9f6b86" \
                          "ca97eba880ebf600d68608"
                }
              }],
              previous_requirements: [{
                requirement: nil,
                groups: [],
                file: "Dockerfile",
                source: {
                  tag: "12.04.5",
                  digest: "18305429afa14ea462f810146ba44d4363ae76e4c8" \
                          "dfc38288cf73aa07485005"
                }
              }],
              package_manager: "docker"
            )
          end

          its(:content) do
            is_expected.to include "FROM ubuntu:17.10@sha256:3ea1ca1aa"
          end
        end
      end

      context "when the dependency has a private registry" do
        let(:dockerfile_body) do
          fixture("docker", "dockerfiles", "private_digest")
        end
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "myreg/ubuntu",
            version: "17.10",
            previous_version: "17.10",
            requirements: [{
              requirement: nil,
              groups: [],
              file: "Dockerfile",
              source: {
                registry: "registry-host.io:5000",
                digest: "3ea1ca1aa8483a38081750953ad75046e6cc9f6b86" \
                        "ca97eba880ebf600d68608"
              }
            }],
            previous_requirements: [{
              requirement: nil,
              groups: [],
              file: "Dockerfile",
              source: {
                registry: "registry-host.io:5000",
                digest: "18305429afa14ea462f810146ba44d4363ae76e4c8" \
                        "dfc38288cf73aa07485005"
              }
            }],
            package_manager: "docker"
          )
        end

        its(:length) { is_expected.to eq(1) }

        describe "the updated Dockerfile" do
          subject(:updated_dockerfile) do
            updated_files.find { |f| f.name == "Dockerfile" }
          end

          its(:content) do
            is_expected.to include(
              "FROM registry-host.io:5000/" \
              "myreg/ubuntu@sha256:3ea1ca1aa"
            )
          end

          its(:content) { is_expected.to include "RUN apt-get update" }
        end
      end
    end

    context "when multiple dockerfiles to be updated" do
      let(:files) { [dockerfile, dockerfile2] }
      let(:dockerfile2) do
        Dependabot::DependencyFile.new(
          name: "custom-name",
          content: dockerfile_body2
        )
      end
      let(:dockerfile_body) { fixture("docker", "dockerfiles", "digest") }
      let(:dockerfile_body2) do
        fixture("docker", "dockerfiles", "digest_and_tag")
      end
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "ubuntu",
          version: "17.10",
          previous_version: "12.04.5",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: {
              digest: "3ea1ca1aa8483a38081750953ad75046e6cc9f6b86" \
                      "ca97eba880ebf600d68608"
            }
          }, {
            requirement: nil,
            groups: [],
            file: "custom-name",
            source: {
              digest: "3ea1ca1aa8483a38081750953ad75046e6cc9f6b86" \
                      "ca97eba880ebf600d68608",
              tag: "17.10"
            }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: {
              digest: "18305429afa14ea462f810146ba44d4363ae76e4c8" \
                      "dfc38288cf73aa07485005"
            }
          }, {
            requirement: nil,
            groups: [],
            file: "custom-name",
            source: {
              digest: "18305429afa14ea462f810146ba44d4363ae76e4c8" \
                      "dfc38288cf73aa07485005",
              tag: "12.04.5"
            }
          }],
          package_manager: "docker"
        )
      end

      describe "the updated Dockerfile" do
        subject { updated_files.find { |f| f.name == "Dockerfile" } }

        its(:content) { is_expected.to include "FROM ubuntu@sha256:3ea1ca1aa" }
      end

      describe "the updated custom-name file" do
        subject { updated_files.find { |f| f.name == "custom-name" } }

        its(:content) do
          is_expected.to include "FROM ubuntu:17.10@sha256:3ea1ca1aa"
        end
      end

      context "when only one needs updating" do
        let(:dockerfile_body) { fixture("docker", "dockerfiles", "bare") }

        let(:dependency) do
          Dependabot::Dependency.new(
            name: "ubuntu",
            version: "17.10",
            previous_version: "12.04.5",
            requirements: [{
              requirement: nil,
              groups: [],
              file: "custom-name",
              source: {
                digest: "3ea1ca1aa8483a38081750953ad75046e6cc9f6b86" \
                        "ca97eba880ebf600d68608",
                tag: "17.10"
              }
            }],
            previous_requirements: [{
              requirement: nil,
              groups: [],
              file: "custom-name",
              source: {
                digest: "18305429afa14ea462f810146ba44d4363ae76e4c8" \
                        "dfc38288cf73aa07485005",
                tag: "12.04.5"
              }
            }],
            package_manager: "docker"
          )
        end

        describe "the updated custom-name file" do
          subject { updated_files.find { |f| f.name == "custom-name" } }

          its(:content) do
            is_expected.to include "FROM ubuntu:17.10@sha256:3ea1ca1aa"
          end
        end
      end
    end

    context "when dockerfile includes platform" do
      let(:dockerfile_body) do
        fixture("docker", "dockerfiles", "platform")
      end
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "node",
          version: "10.9-alpine",
          previous_version: "10-alpine",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "10.9-alpine" }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "10-alpine" }
          }],
          package_manager: "docker"
        )
      end

      describe "the updated Dockerfile" do
        subject(:updated_dockerfile) do
          updated_files.find { |f| f.name == "Dockerfile" }
        end

        its(:content) do
          is_expected.to include "FROM --platform=$BUILDPLATFORM " \
                                 "node:10.9-alpine AS"
        end

        its(:content) { is_expected.to include "FROM node:10.9-alpine\n" }
        its(:content) { is_expected.to include "RUN apk add" }
      end
    end

    context "when the old tag also matches the registry port and the start of the new digest" do
      let(:old_digest) { "18305429afa14ea462f810146ba44d4363ae76e4c8dfc38288cf73aa07485005" }
      let(:new_digest) { "3ea1ca1aa8483a38081750953ad75046e6cc9f6b86ca97eba880ebf600d68608" }
      let(:dockerfile_body) { "FROM my.reg:3/app:3@sha256:#{old_digest}\n" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "app",
          version: "4",
          previous_version: "3",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { registry: "my.reg:3", tag: "4", digest: new_digest }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { registry: "my.reg:3", tag: "3", digest: old_digest }
          }],
          package_manager: "docker"
        )
      end

      it "changes only the tag and the digest" do
        expect(updated_files.first.content).to eq("FROM my.reg:3/app:4@sha256:#{new_digest}\n")
      end
    end

    context "with global ARG defaults" do
      def requirements(sources)
        sources.map { |source| { requirement: nil, groups: [], file: "Dockerfile", source: source } }
      end

      def update(body, name, old_sources, new_sources)
        dependency = Dependabot::Dependency.new(
          name: name,
          version: new_sources.first[:tag],
          previous_version: old_sources.first[:tag],
          requirements: requirements(new_sources),
          previous_requirements: requirements(old_sources),
          package_manager: "docker"
        )
        described_class.new(
          dependency_files: [Dependabot::DependencyFile.new(name: "Dockerfile", content: body)],
          dependencies: [dependency],
          credentials: credentials
        ).updated_dependency_files.fetch(0).content
      end

      def expect_written_back(cases)
        updated = cases.transform_values do |body, name, old, new, _|
          update(body, name, [old], [new])
        rescue StandardError => e
          e.inspect
        end
        expect(updated).to eq(cases.transform_values(&:last))
      end

      it "leaves ARG references alone while the experiment is off" do
        body = "ARG REGISTRY=docker.io\nFROM ${REGISTRY}/ubuntu:17.04\nFROM ubuntu:17.04\n"
        expect(update(body, "ubuntu", [{ tag: "17.04" }], [{ tag: "17.10" }]))
          .to eq("ARG REGISTRY=docker.io\nFROM ${REGISTRY}/ubuntu:17.04\nFROM ubuntu:17.10\n")
      end

      context "when the experiment is on" do
        before { Dependabot::Experiments.register(:docker_global_args, true) }

        it "writes each update back where it was declared" do
          old_digest = "18305429afa14ea462f810146ba44d4363ae76e4c8dfc38288cf73aa07485005"
          new_digest = "3ea1ca1aa8483a38081750953ad75046e6cc9f6b86ca97eba880ebf600d68608"
          cases = {
            "a registry prefix" => [
              "ARG REGISTRY=docker.io\nFROM ${REGISTRY}/ubuntu:17.04\nFROM ubuntu:17.04\n",
              "ubuntu", { tag: "17.04" }, { tag: "17.10" },
              "ARG REGISTRY=docker.io\nFROM ${REGISTRY}/ubuntu:17.10\nFROM ubuntu:17.10\n"
            ],
            "a private registry prefix and a digest" => [
              "ARG REGISTRY=registry-host.io:5000\nFROM ${REGISTRY}/myreg/ubuntu:17.04@sha256:#{old_digest}\n",
              "myreg/ubuntu",
              { registry: "registry-host.io:5000", tag: "17.04", digest: old_digest },
              { registry: "registry-host.io:5000", tag: "17.10", digest: new_digest },
              "ARG REGISTRY=registry-host.io:5000\nFROM ${REGISTRY}/myreg/ubuntu:17.10@sha256:#{new_digest}\n"
            ],
            "the whole image and its digest in an ARG" => [
              "ARG BASE=ubuntu:17.04@sha256:#{old_digest}\nFROM $BASE\n",
              "ubuntu", { tag: "17.04", digest: old_digest }, { tag: "17.10", digest: new_digest },
              "ARG BASE=ubuntu:17.10@sha256:#{new_digest}\nFROM $BASE\n"
            ],
            "the version in an ARG, gaining a digit in front" => [
              "ARG NODE_VERSION=8\nFROM node:${NODE_VERSION}-alpine\n",
              "node", { tag: "8-alpine" }, { tag: "18-alpine" },
              "ARG NODE_VERSION=18\nFROM node:${NODE_VERSION}-alpine\n"
            ],
            "digits in a suffix after the version" => [
              "ARG NODE_VERSION=20.10.0\nFROM node:${NODE_VERSION}-alpine3.20\n",
              "node", { tag: "20.10.0-alpine3.20" }, { tag: "22.12.0-alpine3.20" },
              "ARG NODE_VERSION=22.12.0\nFROM node:${NODE_VERSION}-alpine3.20\n"
            ],
            "a quoted default" => [
              "ARG NODE_VERSION='9-alpine'\nFROM node:${NODE_VERSION}\n",
              "node", { tag: "9-alpine" }, { tag: "10-alpine" },
              "ARG NODE_VERSION='10-alpine'\nFROM node:${NODE_VERSION}\n"
            ],
            "one ARG for several stages of the same image" => [
              "ARG FROM_IMAGE=osrf/ros2:testing-20210605003201\nFROM $FROM_IMAGE AS cacher\nFROM $FROM_IMAGE\n",
              "osrf/ros2", { tag: "testing-20210605003201" }, { tag: "testing-20210701000000" },
              "ARG FROM_IMAGE=osrf/ros2:testing-20210701000000\nFROM $FROM_IMAGE AS cacher\nFROM $FROM_IMAGE\n"
            ],
            "the version in an ARG and the digest on the FROM line" => [
              "ARG NODE_VERSION=14.19\nFROM node:${NODE_VERSION}@sha256:#{old_digest}\n",
              "node", { tag: "14.19", digest: old_digest }, { tag: "14.20", digest: new_digest },
              "ARG NODE_VERSION=14.20\nFROM node:${NODE_VERSION}@sha256:#{new_digest}\n"
            ],
            "CRLF line endings, two references and no final newline" => [
              "ARG REGISTRY=docker.io\r\nARG NODE_VERSION=14.19\r\nFROM ${REGISTRY}/node:${NODE_VERSION}",
              "node", { tag: "14.19" }, { tag: "14.20" },
              "ARG REGISTRY=docker.io\r\nARG NODE_VERSION=14.20\r\nFROM ${REGISTRY}/node:${NODE_VERSION}"
            ],
            "a tag extended and a digest pinned at the same place" => [
              "ARG REGISTRY=docker.io\nFROM ${REGISTRY}/python:3.1\n",
              "python", { tag: "3.1" }, { tag: "3.10", digest: new_digest },
              "ARG REGISTRY=docker.io\nFROM ${REGISTRY}/python:3.10@sha256:#{new_digest}\n"
            ],
            "an ARG in the name of one line and the tag of another" => [
              "ARG V=1\nFROM img${V}:1\nFROM img1:${V}\n",
              "img1", { tag: "1" }, { tag: "2" },
              "ARG V=1\nFROM img${V}:2\nFROM img1:${V}\n"
            ],
            "a digest pinned to a version in an ARG with text after it" => [
              "ARG NODE_VERSION=14\nFROM node:${NODE_VERSION}-alpine AS build\n",
              "node", { tag: "14-alpine" }, { tag: "14-alpine", digest: new_digest },
              "ARG NODE_VERSION=14\nFROM node:${NODE_VERSION}-alpine@sha256:#{new_digest} AS build\n"
            ],
            "a digest pinned after an ARG with an empty default" => [
              "ARG BASE=node:14\nARG SUFFIX=\"\"\nFROM ${BASE}${SUFFIX}\n",
              "node", { tag: "14" }, { tag: "14", digest: new_digest },
              "ARG BASE=node:14\nARG SUFFIX=\"\"\nFROM ${BASE}${SUFFIX}@sha256:#{new_digest}\n"
            ],
            "a tag growing and its digest changing on one line" => [
              "ARG REGISTRY=docker.io\nFROM ${REGISTRY}/python:3.9@sha256:#{old_digest}\n",
              "python", { tag: "3.9", digest: old_digest }, { tag: "3.10", digest: new_digest },
              "ARG REGISTRY=docker.io\nFROM ${REGISTRY}/python:3.10@sha256:#{new_digest}\n"
            ]
          }

          expect_written_back(cases)
        end

        it "writes each tag update back where the version was declared" do
          old_digest = "18305429afa14ea462f810146ba44d4363ae76e4c8dfc38288cf73aa07485005"
          new_digest = "3ea1ca1aa8483a38081750953ad75046e6cc9f6b86ca97eba880ebf600d68608"
          cases = {
            "digits in a prefix before the version" => [
              "ARG APP_VERSION=1.2.3\nFROM app:py3-${APP_VERSION}\n",
              "app", { tag: "py3-1.2.3" }, { tag: "py3-1.3.0" },
              "ARG APP_VERSION=1.3.0\nFROM app:py3-${APP_VERSION}\n"
            ],
            "a v before the version" => [
              "ARG HUGO_VERSION=0.168.0\nFROM ghcr.io/gohugoio/hugo:v${HUGO_VERSION}\n",
              "gohugoio/hugo",
              { registry: "ghcr.io", tag: "v0.168.0" }, { registry: "ghcr.io", tag: "v0.169.0" },
              "ARG HUGO_VERSION=0.169.0\nFROM ghcr.io/gohugoio/hugo:v${HUGO_VERSION}\n"
            ],
            "a v before the version that the new tag doesn't have" => [
              "ARG VERSION=1.2.3\nFROM app:v${VERSION} AS build\nFROM app:v${VERSION}\n",
              "app", { tag: "v1.2.3" }, { tag: "1.3.0" },
              "ARG VERSION=1.3.0\nFROM app:${VERSION} AS build\nFROM app:${VERSION}\n"
            ],
            "a v dropped between a prefix and the version, with a new digest" => [
              "ARG VERSION=1.2.3\nFROM app:dev-v${VERSION}-slim@sha256:#{old_digest}\n",
              "app",
              { tag: "dev-v1.2.3-slim", digest: old_digest }, { tag: "dev-1.3.0-slim", digest: new_digest },
              "ARG VERSION=1.3.0\nFROM app:dev-${VERSION}-slim@sha256:#{new_digest}\n"
            ],
            "a v that only the new tag has" => [
              "ARG VERSION=1.2.3\nFROM app:${VERSION}\n",
              "app", { tag: "1.2.3" }, { tag: "v1.3.0" },
              "ARG VERSION=v1.3.0\nFROM app:${VERSION}\n"
            ],
            "a tag equal to the registry port" => [
              "ARG REGISTRY=my.reg:5000\nFROM ${REGISTRY}/app:5000\n",
              "app", { registry: "my.reg:5000", tag: "5000" }, { registry: "my.reg:5000", tag: "5001" },
              "ARG REGISTRY=my.reg:5000\nFROM ${REGISTRY}/app:5001\n"
            ],
            "a tag equal to the start of the new digest" => [
              "ARG MAJOR=3\nFROM app:${MAJOR}@sha256:#{old_digest}\n",
              "app", { tag: "3", digest: old_digest }, { tag: "4", digest: new_digest },
              "ARG MAJOR=4\nFROM app:${MAJOR}@sha256:#{new_digest}\n"
            ],
            "a segment added between the version in an ARG and the text after it" => [
              "ARG VERSION=1.2.3\nFROM app:${VERSION}-alpine\n",
              "app", { tag: "1.2.3-alpine" }, { tag: "1.2.3-1-alpine" },
              "ARG VERSION=1.2.3-1\nFROM app:${VERSION}-alpine\n"
            ],
            "an ARG after the version" => [
              "ARG ALPINE_VERSION=3.20\nFROM node:20-alpine${ALPINE_VERSION}\n",
              "node", { tag: "20-alpine3.20" }, { tag: "22-alpine3.20" },
              "ARG ALPINE_VERSION=3.20\nFROM node:22-alpine${ALPINE_VERSION}\n"
            ],
            "an ARG with an empty default after the version" => [
              "ARG VARIANT=\"\"\nFROM node:20${VARIANT}\n",
              "node", { tag: "20" }, { tag: "22" },
              "ARG VARIANT=\"\"\nFROM node:22${VARIANT}\n"
            ],
            "an ARG redeclared with a new default, then without one" => [
              "ARG TAG=17.04\nARG TAG=17.10\nARG TAG\nFROM ubuntu:${TAG}\n",
              "ubuntu", { tag: "17.10" }, { tag: "18.04" },
              "ARG TAG=17.04\nARG TAG=18.04\nARG TAG\nFROM ubuntu:${TAG}\n"
            ]
          }

          expect_written_back(cases)
        end

        it "raises instead of writing an update it cannot place" do
          # A change outside the version digits has no checked place to go.
          expect { update("ARG V=14\nFROM node:${V}-alpine\n", "node", [{ tag: "14-alpine" }], [{ tag: "14-slim" }]) }
            .to raise_error(RuntimeError, /Dependabot should have skipped this image/)
        end
      end
    end
  end

  describe "#updated_dependency_files" do
    subject(:updated_files) { yaml_updater.updated_dependency_files }

    it "returns DependencyFile objects" do
      updated_files.each { |f| expect(f).to be_a(Dependabot::DependencyFile) }
    end

    its(:length) { is_expected.to eq(1) }

    describe "the updated podfile" do
      subject(:updated_podfile) do
        updated_files.find { |f| f.name == "multiple.yaml" }
      end

      its(:content) { is_expected.to include "image: ubuntu:17.10\n" }
      its(:content) { is_expected.to include "image: nginx:1.14.2\n" }
      its(:content) { is_expected.to include "kind: Pod" }
    end

    context "when the image contains a hyphen" do
      let(:podfile_body) { fixture("kubernetes", "yaml", "hyphen.yaml") }
      let(:podfile) do
        Dependabot::DependencyFile.new(
          content: podfile_body,
          name: "hyphen.yaml"
        )
      end
      let(:yaml_dependency) do
        Dependabot::Dependency.new(
          name: "nginx",
          version: "1.14.3",
          previous_version: "1.14.2",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "hyphen.yaml",
            source: { tag: "1.14.3" }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "hyphen.yaml",
            source: { tag: "1.14.2" }
          }],
          package_manager: "docker"
        )
      end

      describe "the updated podfile" do
        subject(:updated_podfile) do
          updated_files.find { |f| f.name == "hyphen.yaml" }
        end

        its(:content) { is_expected.to include "  - image: nginx:1.14.3\n    name: nginx" }
        its(:content) { is_expected.to include "kind: Pod" }
      end
    end

    context "when multiple identical lines need to be updated" do
      let(:podfile_body) do
        fixture("kubernetes", "yaml", "multiple_identical.yaml")
      end
      let(:podfile) do
        Dependabot::DependencyFile.new(
          content: podfile_body,
          name: "multiple_identical.yaml"
        )
      end
      let(:yaml_dependency) do
        Dependabot::Dependency.new(
          name: "nginx",
          version: "1.14.3",
          previous_version: "1.14.2",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "multiple_identical.yaml",
            source: { tag: "1.14.3" }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "multiple_identical.yaml",
            source: { tag: "1.14.2" }
          }],
          package_manager: "docker"
        )
      end

      describe "the updated podfile" do
        subject(:updated_podfile) do
          updated_files.find { |f| f.name == "multiple_identical.yaml" }
        end

        its(:content) { is_expected.to include "  - name: nginx2\n    image: nginx:1.14.3" }
        its(:content) { is_expected.to include "  - name: nginx\n    image: nginx:1.14.3" }
        its(:content) { is_expected.to include "kind: Pod" }
      end
    end

    context "when the dependency has a namespace" do
      let(:podfile) do
        Dependabot::DependencyFile.new(
          content: podfile_body,
          name: "namespace.yaml"
        )
      end
      let(:podfile_body) { fixture("kubernetes", "yaml", "namespace.yaml") }
      let(:yaml_dependency) do
        Dependabot::Dependency.new(
          name: "my-repo/nginx",
          version: "1.14.3",
          previous_version: "1.14.2",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "namespace.yaml",
            source: { tag: "1.14.3" }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "namespace.yaml",
            source: { tag: "1.14.2" }
          }],
          package_manager: "docker"
        )
      end

      its(:length) { is_expected.to eq(1) }

      describe "the updated podfile" do
        subject(:updated_podfile) do
          updated_files.find { |f| f.name == "namespace.yaml" }
        end

        its(:content) { is_expected.to include "    image: my-repo/nginx:1.14.3\n" }
        its(:content) { is_expected.to include "kind: Pod\n" }
      end
    end

    context "when the dependency is from a private registry" do
      let(:podfile) do
        Dependabot::DependencyFile.new(
          content: podfile_body,
          name: "private_tag.yaml"
        )
      end
      let(:podfile_body) { fixture("kubernetes", "yaml", "private_tag.yaml") }
      let(:yaml_dependency) do
        Dependabot::Dependency.new(
          name: "myreg/ubuntu",
          version: "17.10",
          previous_version: "17.04",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "private_tag.yaml",
            source: {
              registry: "registry-host.io:5000",
              tag: "17.10"
            }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "private_tag.yaml",
            source: {
              registry: "registry-host.io:5000",
              tag: "17.04"
            }
          }],
          package_manager: "docker"
        )
      end

      its(:length) { is_expected.to eq(1) }

      describe "the updated podfile" do
        subject(:updated_podfile) do
          updated_files.find { |f| f.name == "private_tag.yaml" }
        end

        its(:content) do
          is_expected
            .to include("    image: registry-host.io:5000/myreg/ubuntu:17.10\n")
        end

        its(:content) { is_expected.to include "kind: Pod" }
      end
    end

    context "when the dependency is podfile using the v1 API" do
      let(:podfile) do
        Dependabot::DependencyFile.new(
          content: podfile_body,
          name: "v1_tag.yaml"
        )
      end
      let(:podfile_body) { fixture("kubernetes", "yaml", "v1_tag.yaml") }
      let(:yaml_dependency) do
        Dependabot::Dependency.new(
          name: "myreg/ubuntu",
          version: "17.10",
          previous_version: "17.04",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "v1_tag.yaml",
            source: {
              registry: "docker.io",
              tag: "17.10"
            }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "v1_tag.yaml",
            source: {
              registry: "docker.io",
              tag: "17.04"
            }
          }],
          package_manager: "docker"
        )
      end

      its(:length) { is_expected.to eq(1) }

      describe "the updated podfile" do
        subject(:updated_podfile) do
          updated_files.find { |f| f.name == "v1_tag.yaml" }
        end

        its(:content) do
          is_expected
            .to include("    image: docker.io/myreg/ubuntu:17.10\n")
        end

        its(:content) { is_expected.to include "kind: Pod" }
      end
    end

    context "when the dependency has a digest" do
      let(:podfile) do
        Dependabot::DependencyFile.new(
          content: podfile_body,
          name: "digest.yaml"
        )
      end
      let(:podfile_body) { fixture("kubernetes", "yaml", "digest.yaml") }
      let(:yaml_dependency) do
        Dependabot::Dependency.new(
          name: "ubuntu",
          version: "17.10",
          previous_version: "12.04.5",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "digest.yaml",
            source: {
              digest: "3ea1ca1aa8483a38081750953ad75046e6cc9f6b86" \
                      "ca97eba880ebf600d68608"
            }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "digest.yaml",
            source: {
              digest: "18305429afa14ea462f810146ba44d4363ae76e4c8" \
                      "dfc38288cf73aa07485005"
            }
          }],
          package_manager: "docker"
        )
      end

      its(:length) { is_expected.to eq(1) }

      describe "the updated podfile" do
        subject(:updated_podfile) do
          updated_files.find { |f| f.name == "digest.yaml" }
        end

        its(:content) { is_expected.to include "    image: ubuntu@sha256:3ea1ca1aa" }
        its(:content) { is_expected.to include "kind: Pod" }

        context "when the podfile has a tag as well as a digest" do
          subject(:updated_podfile) do
            updated_files.find { |f| f.name == "digest_and_tag.yaml" }
          end

          let(:podfile) do
            Dependabot::DependencyFile.new(
              content: podfile_body,
              name: "digest_and_tag.yaml"
            )
          end
          let(:podfile_body) do
            fixture("kubernetes", "yaml", "digest_and_tag.yaml")
          end
          let(:yaml_dependency) do
            Dependabot::Dependency.new(
              name: "ubuntu",
              version: "17.10",
              previous_version: "12.04.5",
              requirements: [{
                requirement: nil,
                groups: [],
                file: "digest_and_tag.yaml",
                source: {
                  tag: "17.10",
                  digest: "3ea1ca1aa8483a38081750953ad75046e6cc9f6b86" \
                          "ca97eba880ebf600d68608"
                }
              }],
              previous_requirements: [{
                requirement: nil,
                groups: [],
                file: "digest_and_tag.yaml",
                source: {
                  tag: "12.04.5",
                  digest: "18305429afa14ea462f810146ba44d4363ae76e4c8" \
                          "dfc38288cf73aa07485005"
                }
              }],
              package_manager: "docker"
            )
          end

          its(:content) do
            is_expected.to include "    image: ubuntu:17.10@sha256:3ea1ca1aa"
          end
        end
      end

      context "when the dependency has a private registry" do
        let(:podfile) do
          Dependabot::DependencyFile.new(
            content: podfile_body,
            name: "private_digest.yaml"
          )
        end
        let(:podfile_body) do
          fixture("kubernetes", "yaml", "private_digest.yaml")
        end
        let(:yaml_dependency) do
          Dependabot::Dependency.new(
            name: "myreg/ubuntu",
            version: "17.10",
            previous_version: "17.10",
            requirements: [{
              requirement: nil,
              groups: [],
              file: "private_digest.yaml",
              source: {
                registry: "registry-host.io:5000",
                digest: "3ea1ca1aa8483a38081750953ad75046e6cc9f6b86" \
                        "ca97eba880ebf600d68608"
              }
            }],
            previous_requirements: [{
              requirement: nil,
              groups: [],
              file: "private_digest.yaml",
              source: {
                registry: "registry-host.io:5000",
                digest: "18305429afa14ea462f810146ba44d4363ae76e4c8" \
                        "dfc38288cf73aa07485005"
              }
            }],
            package_manager: "docker"
          )
        end

        its(:length) { is_expected.to eq(1) }

        describe "the updated podfile" do
          subject(:updated_podfile) do
            updated_files.find { |f| f.name == "private_digest.yaml" }
          end

          its(:content) do
            is_expected.to include(
              "image: registry-host.io:5000/" \
              "myreg/ubuntu@sha256:3ea1ca1aa"
            )
          end

          its(:content) { is_expected.to include "kind: Pod" }
        end
      end
    end

    context "when the same image is referenced multiple times in one manifest" do
      let(:podfile) do
        Dependabot::DependencyFile.new(
          content: <<~YAML,
            apiVersion: v1
            kind: Pod
            metadata:
              name: test
            spec:
              initContainers:
                - name: upgrade-ipam
                  image: docker.io/calico/cni:v3.26.1
                - name: install-cni
                  image: docker.io/calico/cni:v3.26.1
          YAML
          name: "calico.yaml"
        )
      end
      let(:yaml_dependency) do
        Dependabot::Dependency.new(
          name: "calico/cni",
          version: "v3.32.2",
          previous_version: "v3.26.1",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "calico.yaml",
            # Docker::FileParser normalizes the "docker.io" registry to nil,
            # even though the manifest keeps the explicit prefix in its text.
            source: { tag: "v3.32.2" }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "calico.yaml",
            source: { tag: "v3.26.1" }
          }],
          package_manager: "docker"
        )
      end

      describe "the updated podfile" do
        subject(:updated_podfile) do
          updated_files.find { |f| f.name == "calico.yaml" }
        end

        its(:content) { is_expected.to include "image: docker.io/calico/cni:v3.32.2" }
        its(:content) { is_expected.to include "- name: upgrade-ipam" }
        its(:content) { is_expected.to include "- name: install-cni" }

        it "updates every occurrence and leaves none on the old version" do
          expect(updated_podfile.content.scan("docker.io/calico/cni:v3.32.2").length).to eq(2)
          expect(updated_podfile.content).not_to include("v3.26.1")
        end
      end
    end

    context "when the same image is referenced three times in one manifest" do
      let(:podfile) do
        Dependabot::DependencyFile.new(
          content: <<~YAML,
            apiVersion: v1
            kind: Pod
            metadata:
              name: test
            spec:
              initContainers:
                - name: upgrade-ipam
                  image: docker.io/calico/cni:v3.26.1
                - name: install-cni
                  image: docker.io/calico/cni:v3.26.1
              containers:
                - name: calico-node
                  image: docker.io/calico/cni:v3.26.1
          YAML
          name: "calico.yaml"
        )
      end
      let(:yaml_dependency) do
        Dependabot::Dependency.new(
          name: "calico/cni",
          version: "v3.32.2",
          previous_version: "v3.26.1",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "calico.yaml",
            source: { tag: "v3.32.2" }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "calico.yaml",
            source: { tag: "v3.26.1" }
          }],
          package_manager: "docker"
        )
      end

      describe "the updated podfile" do
        subject(:updated_podfile) do
          updated_files.find { |f| f.name == "calico.yaml" }
        end

        it "updates all three occurrences" do
          expect(updated_podfile.content.scan("docker.io/calico/cni:v3.32.2").length).to eq(3)
          expect(updated_podfile.content).not_to include("v3.26.1")
        end
      end
    end

    context "when the same image name has different old tags in one manifest" do
      let(:podfile) do
        Dependabot::DependencyFile.new(
          content: <<~YAML,
            apiVersion: v1
            kind: Pod
            metadata:
              name: test
            spec:
              initContainers:
                - name: upgrade-ipam
                  image: docker.io/calico/cni:v3.25.0
                - name: install-cni
                  image: docker.io/calico/cni:v3.26.1
          YAML
          name: "calico.yaml"
        )
      end
      let(:yaml_dependency) do
        Dependabot::Dependency.new(
          name: "calico/cni",
          version: "v3.32.2",
          previous_version: "v3.26.1",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "calico.yaml",
            source: { tag: "v3.32.2" }
          }],
          previous_requirements: [
            {
              requirement: nil,
              groups: [],
              file: "calico.yaml",
              source: { tag: "v3.25.0" }
            },
            {
              requirement: nil,
              groups: [],
              file: "calico.yaml",
              source: { tag: "v3.26.1" }
            }
          ],
          package_manager: "docker"
        )
      end

      describe "the updated podfile" do
        subject(:updated_podfile) do
          updated_files.find { |f| f.name == "calico.yaml" }
        end

        it "updates both differently-tagged occurrences to the new tag" do
          expect(updated_podfile.content.scan("docker.io/calico/cni:v3.32.2").length).to eq(2)
          expect(updated_podfile.content).not_to include("v3.25.0")
          expect(updated_podfile.content).not_to include("v3.26.1")
        end
      end
    end

    context "when multiple yaml to be updated" do
      let(:yaml_files) { [podfile, podfile2] }
      let(:podfile2) do
        Dependabot::DependencyFile.new(
          name: "digest_and_tag.yaml",
          content: podfile_body2
        )
      end
      let(:podfile) do
        Dependabot::DependencyFile.new(
          content: podfile_body,
          name: "digest.yaml"
        )
      end
      let(:podfile_body) { fixture("kubernetes", "yaml", "digest.yaml") }
      let(:podfile_body2) do
        fixture("kubernetes", "yaml", "digest_and_tag.yaml")
      end
      let(:yaml_dependency) do
        Dependabot::Dependency.new(
          name: "ubuntu",
          version: "17.10",
          previous_version: "12.04.5",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "digest.yaml",
            source: {
              digest: "3ea1ca1aa8483a38081750953ad75046e6cc9f6b86" \
                      "ca97eba880ebf600d68608"
            }
          }, {
            requirement: nil,
            groups: [],
            file: "digest_and_tag.yaml",
            source: {
              digest: "3ea1ca1aa8483a38081750953ad75046e6cc9f6b86" \
                      "ca97eba880ebf600d68608",
              tag: "17.10"
            }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "digest.yaml",
            source: {
              digest: "18305429afa14ea462f810146ba44d4363ae76e4c8" \
                      "dfc38288cf73aa07485005"
            }
          }, {
            requirement: nil,
            groups: [],
            file: "digest_and_tag.yaml",
            source: {
              digest: "18305429afa14ea462f810146ba44d4363ae76e4c8" \
                      "dfc38288cf73aa07485005",
              tag: "12.04.5"
            }
          }],
          package_manager: "docker"
        )
      end

      describe "the updated podfile" do
        subject { updated_files.find { |f| f.name == "digest.yaml" } }

        its(:content) { is_expected.to include "image: ubuntu@sha256:3ea1ca1aa" }
      end

      describe "the updated custom-name file" do
        subject { updated_files.find { |f| f.name == "digest_and_tag.yaml" } }

        its(:content) do
          is_expected.to include "image: ubuntu:17.10@sha256:3ea1ca1aa"
        end
      end

      context "when only one needs updating" do
        let(:podfile_body) { fixture("kubernetes", "yaml", "bare.yaml") }

        let(:yaml_dependency) do
          Dependabot::Dependency.new(
            name: "ubuntu",
            version: "17.10",
            previous_version: "12.04.5",
            requirements: [{
              requirement: nil,
              groups: [],
              file: "digest_and_tag.yaml",
              source: {
                tag: "17.10",
                digest: "3ea1ca1aa8483a38081750953ad75046e6cc9f6b86" \
                        "ca97eba880ebf600d68608"
              }
            }],
            previous_requirements: [{
              requirement: nil,
              groups: [],
              file: "digest_and_tag.yaml",
              source: {
                tag: "12.04.5",
                digest: "18305429afa14ea462f810146ba44d4363ae76e4c8" \
                        "dfc38288cf73aa07485005"
              }
            }],
            package_manager: "docker"
          )
        end

        describe "the updated custom-name file" do
          subject { updated_files.find { |f| f.name == "digest_and_tag.yaml" } }

          its(:content) do
            is_expected.to include "image: ubuntu:17.10@sha256:3ea1ca1aa"
          end
        end
      end
    end

    context "when adding a digest to a tag-only YAML image (digest pinning)" do
      let(:podfile) do
        Dependabot::DependencyFile.new(
          content: podfile_body,
          name: "multiple.yaml"
        )
      end
      let(:yaml_dependency) do
        Dependabot::Dependency.new(
          name: "ubuntu",
          version: "17.10",
          previous_version: "17.04",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "multiple.yaml",
            source: {
              tag: "17.10",
              digest: "3ea1ca1aa8483a38081750953ad75046e6cc9f6b86" \
                      "ca97eba880ebf600d68608"
            }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "multiple.yaml",
            source: { tag: "17.04" }
          }],
          package_manager: "docker"
        )
      end

      describe "the updated podfile" do
        subject(:updated_podfile) do
          updated_files.find { |f| f.name == "multiple.yaml" }
        end

        its(:content) do
          is_expected.to include "image: ubuntu:17.10@sha256:3ea1ca1aa8483a38081750953ad75046e6cc9f6b86" \
                                 "ca97eba880ebf600d68608\n"
        end

        its(:content) { is_expected.to include "image: nginx:1.14.2\n" }
        its(:content) { is_expected.to include "kind: Pod" }
      end
    end
  end

  describe "#updated_dependency_files" do
    subject(:updated_files) { helm_updater.updated_dependency_files }

    it "returns DependencyFile objects" do
      updated_files.each { |f| expect(f).to be_a(Dependabot::DependencyFile) }
    end

    its(:length) { is_expected.to eq(1) }

    describe "the updated podfile" do
      subject(:updated_helmfile) do
        updated_files.find { |f| f.name == "values.yaml" }
      end

      its(:content) { is_expected.to include "image:\n  repository: 'nginx'\n  tag: 1.14.3\n" }
    end

    context "when a digest is used" do
      let(:helmfile) do
        Dependabot::DependencyFile.new(
          content: helmfile_body,
          name: "values.yaml"
        )
      end
      let(:helmfile_body) { fixture("helm", "yaml", "digest.yaml") }
      let(:helm_dependency) do
        Dependabot::Dependency.new(
          name: "canonical/ubuntu",
          version: "sha256:c9cf959fd83770dfdefd8fb42cfef0761432af36a764c077aed54bbc5bb25368",
          previous_version: "sha256:295c7be079025306c4f1d65997fcf7adb411c88f139ad1d34b537164aa060369",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "values.yaml",
            source: { tag: "sha256:c9cf959fd83770dfdefd8fb42cfef0761432af36a764c077aed54bbc5bb25368" }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "values.yaml",
            source: { tag: "sha256:295c7be079025306c4f1d65997fcf7adb411c88f139ad1d34b537164aa060369" }
          }],
          package_manager: "docker"
        )
      end

      its(:length) { is_expected.to eq(1) }

      describe "the updated helmfile" do
        subject(:updated_helmfile) do
          updated_files.find { |f| f.name == "values.yaml" }
        end

        its(:content) do
          is_expected.to include "version: 'sha256:c9cf959fd83770dfdefd8fb42cfef0761432af36a7"
        end
      end
    end

    context "when there are multiple images" do
      let(:helmfile) do
        Dependabot::DependencyFile.new(
          content: helmfile_body,
          name: "values.yaml"
        )
      end
      let(:helmfile_body) { fixture("helm", "yaml", "multi-image.yaml") }
      let(:helm_dependency) do
        Dependabot::Dependency.new(
          name: "nginx",
          version: "1.14.3",
          previous_version: "1.14.2",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "values.yaml",
            source: { registry: "burns.azurecr.io", tag: "1.14.3" }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "values.yaml",
            source: { registry: "burns.azurecr.io", tag: "1.14.2" }
          }],
          package_manager: "docker"
        )
      end

      its(:length) { is_expected.to eq(1) }

      describe "the updated helmfile" do
        subject(:updated_helmfile) do
          updated_files.find { |f| f.name == "values.yaml" }
        end

        its(:content) { is_expected.to include "  image:\n    repository: 'nginx'\n    tag: 1.14.3\n" }
        its(:content) { is_expected.to include "  image:\n    repository: 'canonical/ubuntu'\n    tag: 18.04" }
      end
    end

    context "when unrelated Helm images have the same tag" do
      let(:helmfile_body) { fixture("helm", "yaml", "matching-tags.yaml") }
      let(:expected_helmfile_body) { fixture("helm", "yaml", "matching-tags.yaml.updated") }
      let(:registry) { "registry.example.com" }
      let(:helm_dependency) do
        Dependabot::Dependency.new(
          name: "example/api",
          version: "1.3.0",
          previous_version: "1.2.0",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "values.yaml",
            source: { registry: registry, tag: "1.3.0" }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "values.yaml",
            source: { registry: registry, tag: "1.2.0" }
          }],
          package_manager: "docker"
        )
      end

      it "updates only matching image tags, preserving unrelated values and formatting" do
        expect(updated_files.first.content).to eq(expected_helmfile_body)
      end

      context "without a trailing newline" do
        let(:helmfile_body) { super().chomp }
        let(:expected_helmfile_body) { super().chomp }

        it "preserves the missing trailing newline" do
          expect(updated_files.first.content).to eq(expected_helmfile_body)
        end
      end

      context "with an anchored tag shared by another image" do
        let(:helmfile_body) { fixture("helm", "yaml", "anchored-tag.yaml") }

        it "refuses to modify the shared anchor" do
          expect { updated_files }.to raise_error("Expected content to change!")
        end
      end

      context "with Docker Hub images" do
        let(:registry) { nil }
        let(:helmfile_body) do
          fixture("helm", "yaml", "matching-tags.yaml").gsub("registry.example.com", "docker.io")
        end
        let(:expected_helmfile_body) do
          fixture("helm", "yaml", "matching-tags.yaml.updated").gsub("registry.example.com", "docker.io")
        end

        it "matches explicit Docker Hub registries to normalized dependency sources" do
          expect(updated_files.first.content).to eq(expected_helmfile_body)
        end
      end
    end

    context "when there are mixed helm and docker image formats and we update the docker format" do
      let(:helmfile) do
        Dependabot::DependencyFile.new(
          content: helmfile_body,
          name: "values.yaml"
        )
      end
      let(:helmfile_body) { fixture("helm", "yaml", "mixed-image.yaml") }
      let(:helm_dependency) do
        Dependabot::Dependency.new(
          name: "nginx",
          version: "1.14.3",
          previous_version: "1.14.2",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "values.yaml",
            source: { tag: "1.14.3" }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "values.yaml",
            source: { tag: "1.14.2" }
          }],
          package_manager: "docker"
        )
      end

      its(:length) { is_expected.to eq(1) }

      describe "the updated helmfile" do
        subject(:updated_helmfile) do
          updated_files.find { |f| f.name == "values.yaml" }
        end

        its(:content) { is_expected.to include "  image: nginx:1.14.3\n" }
        its(:content) { is_expected.to include "  image:\n    repository: 'canonical/ubuntu'\n    tag: 18.04" }
      end
    end

    context "when version has double quotes" do
      let(:helmfile) do
        Dependabot::DependencyFile.new(
          content: helmfile_body,
          name: "values.yaml"
        )
      end
      let(:helmfile_body) { fixture("helm", "yaml", "double-quotes.yaml") }
      let(:helm_dependency) do
        Dependabot::Dependency.new(
          name: "nginx",
          version: "1.14.3",
          previous_version: "1.14.2",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "values.yaml",
            source: { registry: "registry.example.com", tag: "1.14.3" }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "values.yaml",
            source: { registry: "registry.example.com", tag: "1.14.2" }
          }],
          package_manager: "docker"
        )
      end

      its(:length) { is_expected.to eq(1) }

      describe "the updated helmfile" do
        subject(:updated_helmfile) do
          updated_files.find { |f| f.name == "values.yaml" }
        end

        its(:content) { is_expected.to include "image:\n  repository: \"nginx\"\n  tag: \"1.14.3\"\n" }
      end
    end

    context "with version number" do
      let(:helmfile) do
        Dependabot::DependencyFile.new(
          content: helmfile_body,
          name: "values.yaml"
        )
      end
      let(:helmfile_body) { fixture("helm", "yaml", "values.yaml") }
      let(:helm_dependency) do
        Dependabot::Dependency.new(
          name: "nginx",
          version: "1.14.3",
          previous_version: "1.14.2",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "values.yaml",
            source: { registry: "registry.example.com", tag: "1.14.3" }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "values.yaml",
            source: { registry: "registry.example.com", tag: "1.14.2" }
          }],
          package_manager: "docker"
        )
      end

      its(:length) { is_expected.to eq(1) }

      describe "the updated helmfile" do
        subject(:updated_helmfile) do
          updated_files.find { |f| f.name == "values.yaml" }
        end

        its(:content) { is_expected.to include "image:\n  repository: 'nginx'\n  tag: 1.14.3\n" }
      end
    end

    context "when version has single quotes" do
      let(:helmfile) do
        Dependabot::DependencyFile.new(
          content: helmfile_body,
          name: "values.yaml"
        )
      end
      let(:helmfile_body) { fixture("helm", "yaml", "single-quotes.yaml") }
      let(:helm_dependency) do
        Dependabot::Dependency.new(
          name: "nginx",
          version: "1.14.3",
          previous_version: "1.14.2",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "values.yaml",
            source: { registry: "registry.example.com", tag: "1.14.3" }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "values.yaml",
            source: { registry: "registry.example.com", tag: "1.14.2" }
          }],
          package_manager: "docker"
        )
      end

      its(:length) { is_expected.to eq(1) }

      describe "the updated helmfile" do
        subject(:updated_helmfile) do
          updated_files.find { |f| f.name == "values.yaml" }
        end

        its(:content) { is_expected.to include "image:\n  repository: 'nginx'\n  tag: '1.14.3'\n" }
      end
    end

    context "when alternate version format" do
      let(:helmfile) do
        Dependabot::DependencyFile.new(
          content: helmfile_body,
          name: "values.yaml"
        )
      end
      let(:helmfile_body) { fixture("helm", "yaml", "no-registry.yaml") }
      let(:helm_dependency) do
        Dependabot::Dependency.new(
          name: "sql/sql",
          version: "v1.2.4",
          previous_version: "v1.2.3",
          requirements: [{
            requirement: nil,
            groups: [],
            file: "values.yaml",
            source: { registry: "mcr.microsoft.com", tag: "v1.2.4" }
          }],
          previous_requirements: [{
            requirement: nil,
            groups: [],
            file: "values.yaml",
            source: { registry: "mcr.microsoft.com", tag: "v1.2.3" }
          }],
          package_manager: "docker"
        )
      end

      its(:length) { is_expected.to eq(1) }

      describe "the updated helmfile" do
        subject(:updated_helmfile) do
          updated_files.find { |f| f.name == "values.yaml" }
        end

        its(:content) { is_expected.to include "image:\n  repository: 'mcr.microsoft.com/sql/sql'\n  version: v1.2.4" }
      end
    end
  end
end
