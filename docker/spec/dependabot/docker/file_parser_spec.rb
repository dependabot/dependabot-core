# typed: true
# frozen_string_literal: true

require "spec_helper"
require "timeout"
require "dependabot/credential"
require "dependabot/dependency_file"
require "dependabot/source"
require "dependabot/docker/file_parser"
require_common_spec "file_parsers/shared_examples_for_file_parsers"

RSpec.describe Dependabot::Docker::FileParser do
  let(:helm_parser) { described_class.new(dependency_files: helmfiles, source: source) }
  let(:helmfile_fixture_name) { "values.yaml" }
  let(:helmfile_body) do
    fixture("helm", "yaml", helmfile_fixture_name)
  end
  let(:helmfile) do
    Dependabot::DependencyFile.new(name: helmfile_fixture_name, content: helmfile_body)
  end
  let(:helmfiles) { [helmfile] }
  let(:yaml_parser) { described_class.new(dependency_files: podfiles, source: source) }
  let(:podfile_fixture_name) { "pod.yaml" }
  let(:podfile_body) do
    fixture("kubernetes", "yaml", podfile_fixture_name)
  end
  let(:podfile) do
    Dependabot::DependencyFile.new(name: podfile_fixture_name, content: podfile_body)
  end
  let(:podfiles) { [podfile] }
  let(:source) do
    Dependabot::Source.new(
      provider: "github",
      repo: "gocardless/bump",
      directory: "/"
    )
  end
  let(:parser) { described_class.new(dependency_files: files, source: source) }
  let(:dockerfile_fixture_name) { "tag" }
  let(:dockerfile_body) do
    fixture("docker", "dockerfiles", dockerfile_fixture_name)
  end
  let(:dockerfile) do
    Dependabot::DependencyFile.new(name: "Dockerfile", content: dockerfile_body)
  end
  let(:files) { [dockerfile] }

  it_behaves_like "a dependency file parser"

  describe "parse" do
    subject(:dependencies) { parser.parse }

    its(:length) { is_expected.to eq(1) }

    describe "the first dependency" do
      subject(:dependency) { dependencies.first }

      let(:expected_requirements) do
        [{
          requirement: nil,
          groups: [],
          file: "Dockerfile",
          source: { tag: "17.04" }
        }]
      end

      it "has the right details" do
        expect(dependency).to be_a(Dependabot::Dependency)
        expect(dependency.name).to eq("ubuntu")
        expect(dependency.version).to eq("17.04")
        expect(dependency.requirements).to eq(expected_requirements)
      end
    end

    context "with no tag or digest" do
      let(:dockerfile_fixture_name) { "bare" }

      its(:length) { is_expected.to eq(0) }
    end

    context "when a Dockerfile cannot be parsed" do
      let(:error) { Dependabot::DependencyFileNotParseable.new("/Dockerfile") }

      before do
        allow(dockerfile).to receive(:content).and_raise(error)
      end

      it "raises the unparseable file error" do
        expect { dependencies }.to raise_error(error)
      end
    end

    context "with a name" do
      let(:dockerfile_fixture_name) { "name" }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "17.04" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("ubuntu")
          expect(dependency.version).to eq("17.04")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end
    end

    context "with a namespace" do
      let(:dockerfile_fixture_name) { "namespace" }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "17.04" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("my-fork/ubuntu")
          expect(dependency.version).to eq("17.04")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end
    end

    context "with a namespace with digest" do
      let(:dockerfile_fixture_name) { "namespace_digest" }
      let(:registry_tags) { fixture("docker", "registry_tags", "ubuntu_namespace.json") }
      let(:repo_url) { "https://registry.hub.docker.com/v2/my-fork/ubuntu/" }
      let(:digest_headers) do
        JSON.parse(
          fixture("docker", "registry_manifest_headers", "ubuntu_12.04.5.json")
        )
      end

      before do
        stub_request(:head, repo_url + "manifests/10.04")
          .and_return(status: 404)

        stub_request(:head, repo_url + "manifests/12.04.5")
          .and_return(status: 200, body: "", headers: digest_headers)
        auth_url = "https://auth.docker.io/token?service=registry.docker.io"
        stub_request(:get, auth_url)
          .and_return(status: 200, body: { token: "token" }.to_json)

        tags_url = repo_url + "tags/list"
        stub_request(:get, tags_url)
          .and_return(status: 200, body: registry_tags)
      end

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { digest: "18305429afa14ea462f810146ba44d4363ae76e4c8dfc38288cf73aa07485005" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("my-fork/ubuntu")
          expect(dependency.version).to eq("18305429afa14ea462f810146ba44d4363ae76e4c8dfc38288cf73aa07485005")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end
    end

    context "with a mixed-case FROM instruction" do
      let(:dockerfile_fixture_name) { "case" }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "17.04" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("ubuntu")
          expect(dependency.version).to eq("17.04")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end
    end

    context "with a non-numeric version" do
      let(:dockerfile_body) { "FROM ubuntu:artful" }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "artful" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("ubuntu")
          expect(dependency.version).to eq("artful")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end
    end

    context "with a digest" do
      let(:dockerfile_fixture_name) { "digest" }
      let(:registry_tags) { fixture("docker", "registry_tags", "ubuntu.json") }
      let(:digest_headers) do
        JSON.parse(
          fixture("docker", "registry_manifest_headers", "ubuntu_12.04.5.json")
        )
      end

      let(:repo_url) { "https://registry.hub.docker.com/v2/library/ubuntu/" }

      before do
        auth_url = "https://auth.docker.io/token?service=registry.docker.io"
        stub_request(:get, auth_url)
          .and_return(status: 200, body: { token: "token" }.to_json)

        tags_url = repo_url + "tags/list"
        stub_request(:get, tags_url)
          .and_return(status: 200, body: registry_tags)
      end

      context "when the digest doesn't match any tags" do
        let(:registry_tags) do
          fixture("docker", "registry_tags", "small_ubuntu.json")
        end

        before do
          digest_headers["docker_content_digest"] = "nomatch"
          ubuntu_url = "https://registry.hub.docker.com/v2/library/ubuntu/"
          stub_request(:head, /#{Regexp.quote(ubuntu_url)}manifests/)
            .and_return(status: 200, body: "", headers: digest_headers)
        end

        its(:length) { is_expected.to eq(1) }
      end

      context "when the digest matches a tag" do
        before do
          stub_request(:head, repo_url + "manifests/10.04")
            .and_return(status: 404)

          stub_request(:head, repo_url + "manifests/12.04.5")
            .and_return(status: 200, body: "", headers: digest_headers)
        end

        its(:length) { is_expected.to eq(1) }

        describe "the first dependency" do
          subject(:dependency) { dependencies.first }

          let(:expected_requirements) do
            [{
              requirement: nil,
              groups: [],
              file: "Dockerfile",
              source: {
                digest: "18305429afa14ea462f810146ba44d4363ae76e4c8d" \
                        "fc38288cf73aa07485005"
              }
            }]
          end

          it "has the right details" do
            expect(dependency).to be_a(Dependabot::Dependency)
            expect(dependency.name).to eq("ubuntu")
            expect(dependency.version).to eq("18305429afa14ea462f810146ba44d4363ae76e4c8dfc38288cf73aa07485005")
            expect(dependency.requirements).to eq(expected_requirements)
          end
        end

        context "with replaces-base" do
          let(:dockerfile_fixture_name) { "digest" }
          let(:repo_url) { "https://registry-host.io:5000/v2/ubuntu/" }

          before do
            tags_url = repo_url + "tags/list"
            stub_request(:get, tags_url)
              .and_return(status: 200, body: registry_tags)
          end

          context "when replaces-base is false" do
            let(:repo_url) { "https://registry.hub.docker.com/v2/library/ubuntu/" }
            let(:credentials) do
              [Dependabot::Credential.new(
                {
                  "type" => "docker_registry",
                  "registry" => "registry-host.io:5000",
                  "replaces-base" => false
                }
              )]
            end
            let(:parser) do
              described_class.new(
                dependency_files: files,
                credentials: credentials,
                source: source
              )
            end

            before do
              stub_request(:head, repo_url + "manifests/10.04")
                .and_return(status: 404)

              stub_request(:head, repo_url + "manifests/12.04.5")
                .and_return(status: 200, body: "", headers: digest_headers)
            end

            its(:length) { is_expected.to eq(1) }

            describe "the first dependency" do
              subject(:dependency) { dependencies.first }

              let(:expected_requirements) do
                [{
                  requirement: nil,
                  groups: [],
                  file: "Dockerfile",
                  source: {
                    digest: "18305429afa14ea462f810146ba44d4363ae76e4c8d" \
                            "fc38288cf73aa07485005"
                  }
                }]
              end

              it "has the right details" do
                expect(dependency).to be_a(Dependabot::Dependency)
                expect(dependency.name).to eq("ubuntu")
                expect(dependency.version).to eq(
                  "18305429afa14ea462f810146ba44d4363ae76e4c8d" \
                  "fc38288cf73aa07485005"
                )
                expect(dependency.requirements).to eq(expected_requirements)
              end
            end
          end
        end
      end
    end

    context "with a tag and digest" do
      subject(:dependency) { dependencies.first }

      let(:dockerfile_fixture_name) { "digest_and_tag" }
      let(:registry_tags) { fixture("docker", "registry_tags", "ubuntu.json") }
      let(:digest_headers) do
        JSON.parse(
          fixture("docker", "registry_manifest_headers", "ubuntu_12.04.5.json")
        )
      end

      let(:repo_url) { "https://registry.hub.docker.com/v2/library/ubuntu/" }

      before do
        auth_url = "https://auth.docker.io/token?service=registry.docker.io"
        stub_request(:get, auth_url)
          .and_return(status: 200, body: { token: "token" }.to_json)

        tags_url = repo_url + "tags/list"
        stub_request(:get, tags_url)
          .and_return(status: 200, body: registry_tags)
      end

      it "determines the correct version" do
        expect(dependency).to be_a(Dependabot::Dependency)
        expect(dependency.name).to eq("ubuntu")
        expect(dependency.version).to eq("12.04.5")
        expect(dependency.requirements).to eq(
          [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: {
              tag: "12.04.5",
              digest: "18305429afa14ea462f810146ba44d4363ae76e4c8dfc38288cf73aa07485005"
            }
          }]
        )
      end
    end

    context "with multiple FROM lines" do
      let(:dockerfile_fixture_name) { "multiple" }

      its(:length) { is_expected.to eq(2) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "17.04" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("ubuntu")
          expect(dependency.version).to eq("17.04")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end

      describe "the second dependency" do
        subject(:dependency) { dependencies.last }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "3.6.3" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("python")
          expect(dependency.version).to eq("3.6.3")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end

      context "when the lines are identical" do
        let(:dockerfile_fixture_name) { "multiple_identical" }

        its(:length) { is_expected.to eq(1) }

        describe "the first dependency" do
          subject(:dependency) { dependencies.first }

          let(:expected_requirements) do
            [{
              requirement: nil,
              groups: [],
              file: "Dockerfile",
              source: { tag: "10-alpine" }
            }]
          end

          it "has the right details" do
            expect(dependency).to be_a(Dependabot::Dependency)
            expect(dependency.name).to eq("node")
            expect(dependency.version).to eq("10-alpine")
            expect(dependency.requirements).to eq(expected_requirements)
          end
        end
      end
    end

    context "with a v1 dockerhub reference and a tag" do
      let(:dockerfile_fixture_name) { "v1_tag" }

      its(:length) { is_expected.to eq(1) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "17.04" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("myreg/ubuntu")
          expect(dependency.version).to eq("17.04")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end
    end

    context "with a _ in the tag" do
      let(:dockerfile_fixture_name) { "underscore" }

      its(:length) { is_expected.to eq(1) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: {
              registry: "registry-host.io:5000",
              tag: "someRepo_19700101.4"
            }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("myreg/ubuntu")
          expect(dependency.version).to eq("someRepo_19700101.4")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end
    end

    context "with a private registry and a tag" do
      let(:dockerfile_fixture_name) { "private_tag" }

      its(:length) { is_expected.to eq(1) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: {
              registry: "registry-host.io:5000",
              tag: "17.04"
            }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("myreg/ubuntu")
          expect(dependency.version).to eq("17.04")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end

      context "when the registry has no port" do
        let(:dockerfile_fixture_name) { "private_no_port" }

        its(:length) { is_expected.to eq(1) }

        describe "the first dependency" do
          subject(:dependency) { dependencies.first }

          let(:expected_requirements) do
            [{
              requirement: nil,
              groups: [],
              file: "Dockerfile",
              source: {
                registry: "aws-account-id.dkr.ecr.region.amazonaws.com",
                tag: "17.04"
              }
            }]
          end

          it "has the right details" do
            expect(dependency).to be_a(Dependabot::Dependency)
            expect(dependency.name).to eq("myreg/ubuntu")
            expect(dependency.version).to eq("17.04")
            expect(dependency.requirements).to eq(expected_requirements)
          end
        end
      end
    end

    context "with a non-standard filename" do
      let(:dockerfile) do
        Dependabot::DependencyFile.new(
          name: "custom-name",
          content: dockerfile_body
        )
      end

      its(:length) { is_expected.to eq(1) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "custom-name",
            source: { tag: "17.04" }
          }]
        end

        its(:requirements) { is_expected.to eq(expected_requirements) }
      end
    end

    context "with multiple dockerfiles" do
      let(:files) { [dockerfile, dockerfile2] }
      let(:dockerfile2) do
        Dependabot::DependencyFile.new(
          name: "custom-name",
          content: dockerfile_body2
        )
      end
      let(:dockerfile_body2) { fixture("docker", "dockerfiles", "namespace") }

      its(:length) { is_expected.to eq(2) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "17.04" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("ubuntu")
          expect(dependency.version).to eq("17.04")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end

      describe "the second dependency" do
        subject(:dependency) { dependencies.last }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "custom-name",
            source: { tag: "17.04" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("my-fork/ubuntu")
          expect(dependency.version).to eq("17.04")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end
    end

    context "with a platform" do
      let(:dockerfile_body) { "FROM --platform=linux/amd64 ubuntu:artful" }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "artful", platform: "linux/amd64" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("ubuntu")
          expect(dependency.version).to eq("artful")
          expect(dependency.requirements).to eq(expected_requirements)

          ecosystem = parser.ecosystem

          expect(ecosystem.name).to eq("docker")
          expect(ecosystem.package_manager.name).to eq("docker")

          expect(ecosystem.package_manager.deprecated?).to be false
          expect(ecosystem.package_manager.unsupported?).to be false
        end
      end
    end

    context "with a build-arg platform placeholder" do
      let(:dockerfile_body) { "FROM --platform=$BUILDPLATFORM ubuntu:artful" }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "Dockerfile",
            source: { tag: "artful", platform: "$BUILDPLATFORM" }
          }]
        end

        it "captures the raw platform value" do
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end
    end

    context "with global ARG defaults" do
      def reported(body)
        file = Dependabot::DependencyFile.new(name: "Dockerfile", content: body)
        described_class.new(dependency_files: [file], source: source).parse.map do |dependency|
          [dependency.name, dependency.version, dependency.requirements]
        end
      end

      def expect_reported(cases)
        expect(cases.transform_values { |body, _| reported(body) }).to eq(
          cases.transform_values do |_, expected|
            expected.map do |name, version, image_sources|
              requirements = [image_sources].flatten.map do |image_source|
                { requirement: nil, groups: [], file: "Dockerfile", source: image_source }
              end
              [name, version, requirements]
            end
          end
        )
      end

      it "leaves ARG references alone while the experiment is off" do
        expect_reported(
          {
            "a registry prefix" => ["ARG REGISTRY=docker.io\nFROM ${REGISTRY}/ubuntu:17.04\n", []],
            "an ARG after the version" => [
              "ARG VARIANT=-alpine\nFROM node:14${VARIANT}\n",
              [["node", "14", { tag: "14" }]]
            ]
          }
        )
      end

      context "when the experiment is on" do
        before { Dependabot::Experiments.register(:docker_global_args, true) }

        it "reports the images it can write updates back for" do
          digest = "2695d3e10e69cc500a16eae6d6629c803c43ab075fa5ce60813a0fc49c47e859"
          expect_reported(
            {
              "a registry prefix" => [
                "ARG REGISTRY=docker.io\nFROM ${REGISTRY}/ubuntu:18.04@sha256:#{digest}\n",
                [["ubuntu", "18.04", { tag: "18.04", digest: digest }]]
              ],
              "a private registry in a bare reference" => [
                "ARG REGISTRY=registry-host.io:5000\nFROM $REGISTRY/myreg/ubuntu:17.04\n",
                [["myreg/ubuntu", "17.04", { registry: "registry-host.io:5000", tag: "17.04" }]]
              ],
              "a registry ARG shared by two images" => [
                "ARG REGISTRY=docker.io\nFROM ${REGISTRY}/ubuntu:17.04\nFROM ${REGISTRY}/python:3.12\n",
                [["ubuntu", "17.04", { tag: "17.04" }], ["python", "3.12", { tag: "3.12" }]]
              ],
              "the version in an ARG" => [
                "ARG NODE_VERSION=14.20\nFROM node:${NODE_VERSION}-alpine as code\n",
                [["node", "14.20-alpine", { tag: "14.20-alpine" }]]
              ],
              "a quoted default" => [
                "ARG NODE_VERSION=\"24.22.1-alpine3.23\"\nFROM node:${NODE_VERSION}\n",
                [["node", "24.22.1-alpine3.23", { tag: "24.22.1-alpine3.23" }]]
              ],
              "an ARG redeclared with a new default, then without one" => [
                "ARG TAG=17.04\nARG TAG=17.10\nARG TAG\nFROM ubuntu:${TAG}\n",
                [["ubuntu", "17.10", { tag: "17.10" }]]
              ],
              "one ARG for several stages of the same image" => [
                "ARG FROM_IMAGE=osrf/ros2:testing-20210605003201\nFROM $FROM_IMAGE AS cacher\nFROM $FROM_IMAGE\n",
                [["osrf/ros2", "testing-20210605003201", { tag: "testing-20210605003201" }]]
              ],
              "lowercase instructions" => [
                "arg TAG=17.04\nfrom ubuntu:${TAG}\n",
                [["ubuntu", "17.04", { tag: "17.04" }]]
              ],
              "a build platform placeholder" => [
                "ARG NODE_VERSION=10-alpine\nFROM --platform=$BUILDPLATFORM node:${NODE_VERSION}\n",
                [["node", "10-alpine", { tag: "10-alpine", platform: "$BUILDPLATFORM" }]]
              ],
              "a continued RUN line that starts with from" => [
                "ARG VERSION=3.12\nFROM python:${VERSION}\nRUN python -c \"\\\nfrom os import path; \\\n" \
                "print(path)\"\n",
                [["python", "3.12", { tag: "3.12" }]]
              ],
              "a commented-out ARG" => [
                "ARG REGISTRY=docker.io\n#ARG REGISTRY=mirror.example/docker.io\nFROM ${REGISTRY}/ubuntu:17.04\n",
                [["ubuntu", "17.04", { tag: "17.04" }]]
              ],
              "digits in a suffix after the version" => [
                "ARG NODE_VERSION=20.10.0\nFROM node:${NODE_VERSION}-alpine3.20\n",
                [["node", "20.10.0-alpine3.20", { tag: "20.10.0-alpine3.20" }]]
              ],
              "digits in a prefix before the version" => [
                "ARG APP_VERSION=1.2.3\nFROM app:py3-${APP_VERSION}\n",
                [["app", "py3-1.2.3", { tag: "py3-1.2.3" }]]
              ],
              "text before the version digits" => [
                "ARG HUGO_VERSION=0.168.0\nFROM ghcr.io/gohugoio/hugo:v${HUGO_VERSION}\n",
                [["gohugoio/hugo", "v0.168.0", { registry: "ghcr.io", tag: "v0.168.0" }]]
              ],
              "one image in two stages, one with a platform" => [
                "ARG NODE_VERSION=14\nFROM --platform=$BUILDPLATFORM node:${NODE_VERSION} AS build\n" \
                "FROM node:${NODE_VERSION}\n",
                [["node", "14", [{ tag: "14", platform: "$BUILDPLATFORM" }, { tag: "14" }]]]
              ],
              "a FROM line continued after its image reference" => [
                "ARG VERSION=3.12\nFROM python:${VERSION} \\\n  AS build\n",
                [["python", "3.12", { tag: "3.12" }]]
              ],
              "a comment ending in a backslash before the first FROM" => [
                "#   docker build \\\n#     --build-arg TAG=17.10 .\nARG TAG=17.04\nFROM ubuntu:${TAG}\n",
                [["ubuntu", "17.04", { tag: "17.04" }]]
              ]
            }
          )
        end

        it "skips the images it cannot write updates back for and reports the rest" do
          expect_reported(
            {
              "an ARG declared after the first FROM" => [
                "FROM ubuntu:17.04 AS base\nARG PYTHON_VERSION=3.12\nFROM python:${PYTHON_VERSION}\n",
                [["ubuntu", "17.04", { tag: "17.04" }]]
              ],
              "a version split over two ARGs" => [
                "ARG MAJOR=14\nARG MINOR=19\nFROM node:${MAJOR}.${MINOR}\n",
                []
              ],
              "a version split between an ARG and a letter after it" => [
                "ARG VERSION=1.0.2\nFROM app:${VERSION}k\n",
                []
              ],
              "a v and the version after it in two ARGs" => [
                "ARG IMAGE=app:v\nARG VERSION=1.2.3\nFROM ${IMAGE}${VERSION}\n",
                []
              ],
              "a version ARG shared with another image" => [
                "ARG VERSION=3.12\nFROM python:${VERSION}\nFROM my-fork/python:${VERSION}\n",
                []
              ],
              "a version ARG shared with an indented FROM line" => [
                "ARG VERSION=3.12\nFROM python:${VERSION} AS build\n  FROM python:${VERSION}\n",
                []
              ],
              "a version ARG used with a modifier by another image" => [
                "ARG VERSION=3.12\nFROM python:${VERSION} AS build\nFROM my-fork/python:${VERSION:-3.11} AS runtime\n",
                []
              ],
              "a version ARG in the platform of another FROM line" => [
                "ARG V=14\nFROM node:${V}\nFROM --platform=$V alpine:3.19\n",
                [["alpine", "3.19", { tag: "3.19", platform: "$V" }]]
              ],
              "a version ARG in the default of another global ARG" => [
                "ARG VERSION=3.12\nARG FORK=my-fork/python:${VERSION}\nFROM python:${VERSION}\nFROM ${FORK}\n",
                []
              ],
              "a version ARG shared with another image on a continued FROM line" => [
                "ARG VERSION=3.12\nFROM python:${VERSION} AS build\n" \
                "FROM --platform=linux/amd64 \\\n    my-fork/python:${VERSION} AS runtime\n",
                []
              ],
              "a version ARG shared with another image through a continued reference" => [
                "ARG VERSION=3.12\nFROM python:${VERSION} AS build\nFROM my-fork/python:\\\n${VERSION}\n",
                []
              ],
              "a version ARG shared by a pinned and an unpinned image" => [
                "ARG GO_VERSION=1.25.6\nFROM golang:${GO_VERSION}@sha256:#{'a' * 64} AS build\n" \
                "FROM golang:${GO_VERSION}\n",
                []
              ],
              "a version ARG that is also part of the image name" => [
                "ARG PY=3\nFROM ghcr.io/org/python${PY}:${PY}\n",
                []
              ],
              "a reference without a default after the version" => [
                "ARG NODE_VERSION=14.19\nARG VARIANT\nFROM node:${NODE_VERSION}${VARIANT}\n",
                []
              ],
              "a registry the parser would read as the image name" => [
                "ARG REGISTRY=localhost:5000\nFROM ${REGISTRY}/app:1.0\n",
                []
              ],
              "an ARG redeclared in a form that is not supported" => [
                "ARG TAG=17.04\nARG TAG=17.10 OTHER=1\nFROM ubuntu:${TAG}\n",
                []
              ],
              "an ARG redeclared on a continued line" => [
                "ARG NODE_VERSION=14.19\nARG REGISTRY=docker.io \\\n    NODE_VERSION=16.0\nFROM node:${NODE_VERSION}\n",
                []
              ],
              "an escape directive" => [
                "# escape=`\nARG NODE_VERSION=14.19\nFROM node:${NODE_VERSION}\n",
                []
              ],
              "a commit hash without digits in an ARG after the version" => [
                "ARG SHA=gabcdefa\nFROM img:v3.10.0-169-${SHA}\n",
                []
              ],
              "a digest split between the FROM line and an ARG" => [
                "ARG DIGEST=#{'a' * 64}\nFROM node:14@sha256:${DIGEST}\n",
                []
              ],
              "a modifier after the version, next to the same image without an ARG" => [
                "ARG VARIANT=-alpine\nFROM node:14${VARIANT:-}\nFROM node:14-slim\n",
                [["node", "14-slim", { tag: "14-slim" }]]
              ]
            }
          )
        end

        it "skips a long image name with an unresolved tag without backtracking" do
          body = "ARG REGISTRY=ghcr.io\n" \
                 "FROM ${REGISTRY}/open-telemetry/opentelemetry-collector-contrib:${VERSION}\n"
          expect(Timeout.timeout(5) { reported(body) }).to be_empty
        end

        it "skips unpinned images with a name or tag from an ARG while digests are pinned" do
          Dependabot::Experiments.register(:docker_pin_digests, true)
          digest = "2695d3e10e69cc500a16eae6d6629c803c43ab075fa5ce60813a0fc49c47e859"
          expect_reported(
            {
              "a version in an ARG" => ["ARG NODE_VERSION=20\nFROM node:${NODE_VERSION}-alpine\n", []],
              "the whole image in an ARG" => ["ARG BASE=ubuntu:22.04\nFROM $BASE\n", []],
              "an ARG after the version in the tag" => [
                "ARG ALPINE_VERSION=3.20\nFROM node:20-alpine${ALPINE_VERSION}\n",
                []
              ],
              "an ARG with an empty default after the version" => [
                "ARG VARIANT=\"\"\nFROM node:20${VARIANT}\n",
                []
              ],
              "an ARG with an empty default before the version" => [
                "ARG PREFIX=\nFROM node:${PREFIX}20\n",
                []
              ],
              "an image name in an ARG" => ["ARG IMAGE=node\nFROM ${IMAGE}:20\n", []],
              "an ARG with an empty default at the end of the image name" => [
                "ARG FLAVOR=\nFROM node${FLAVOR}:20\n",
                []
              ],
              "an ARG with an empty default before the image name" => [
                "ARG PREFIX=\nFROM docker.io/${PREFIX}node:20\n",
                []
              ],
              "a registry and its slash in an ARG" => [
                "ARG PREFIX=mirror.io/\nFROM ${PREFIX}node:20\n",
                []
              ],
              "a version in an ARG, already pinned" => [
                "ARG NODE_VERSION=20\nFROM node:${NODE_VERSION}@sha256:#{digest}\n",
                [["node", "20", { tag: "20", digest: digest }]]
              ],
              "a registry in an ARG" => [
                "ARG REGISTRY=docker.io\nFROM ${REGISTRY}/ubuntu:22.04\n",
                [["ubuntu", "22.04", { tag: "22.04" }]]
              ],
              "a registry and namespace in an ARG" => [
                "ARG MIRROR=my.reg/team\nFROM ${MIRROR}/ubuntu:22.04\n",
                [["team/ubuntu", "22.04", { registry: "my.reg", tag: "22.04" }]]
              ]
            }
          )
        end

        it "logs why it skips a FROM line" do
          allow(Dependabot.logger).to receive(:info)
          reported("ARG VERSION=3.12\nFROM python:${VERSION}\nFROM my-fork/python:${VERSION}\nFROM ${OTHER}\n")
          expect(Dependabot.logger).to have_received(:info).with(
            "Skipping the FROM line on line 2 of /Dockerfile: " \
            "an ARG in its version or digest is also used elsewhere"
          )
          expect(Dependabot.logger).to have_received(:info).with(
            "Skipping the FROM line on line 4 of /Dockerfile: " \
            "it uses no global ARG with a default that can be substituted"
          )
        end
      end
    end
  end

  describe "YAML parse" do
    subject(:dependencies) { yaml_parser.parse }

    its(:length) { is_expected.to eq(1) }

    describe "the first dependency" do
      subject(:dependency) { dependencies.first }

      let(:expected_requirements) do
        [{
          requirement: nil,
          groups: [],
          file: "pod.yaml",
          source: { tag: "1.14.2" }
        }]
      end

      it "has the right details" do
        expect(dependency).to be_a(Dependabot::Dependency)
        expect(dependency.name).to eq("nginx")
        expect(dependency.version).to eq("1.14.2")
        expect(dependency.requirements).to eq(expected_requirements)
      end
    end

    context "with unknown tag" do
      let(:podfile_fixture_name) { "unexpected_image.yaml" }

      its(:length) { is_expected.to eq(0) }
    end

    context "with no tag or digest" do
      let(:podfile_fixture_name) { "bare.yaml" }

      its(:length) { is_expected.to eq(0) }
    end

    context "with a namespace" do
      let(:podfile_fixture_name) { "namespace.yaml" }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "namespace.yaml",
            source: { tag: "1.14.2" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("my-repo/nginx")
          expect(dependency.version).to eq("1.14.2")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end
    end

    context "with a non-numeric version" do
      let(:podfile_fixture_name) { "non-numeric.yaml" }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "non-numeric.yaml",
            source: { tag: "fancy" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("nginx")
          expect(dependency.version).to eq("fancy")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end
    end

    context "with a digest" do
      let(:podfile_fixture_name) { "digest.yaml" }
      let(:registry_tags) { fixture("docker", "registry_tags", "ubuntu.json") }
      let(:digest_headers) do
        JSON.parse(
          fixture("docker", "registry_manifest_headers", "ubuntu_12.04.5.json")
        )
      end

      let(:repo_url) { "https://registry.hub.docker.com/v2/library/ubuntu/" }

      before do
        auth_url = "https://auth.docker.io/token?service=registry.docker.io"
        stub_request(:get, auth_url)
          .and_return(status: 200, body: { token: "token" }.to_json)

        tags_url = repo_url + "tags/list"
        stub_request(:get, tags_url)
          .and_return(status: 200, body: registry_tags)
      end

      context "when the digest doesn't match any tags" do
        let(:registry_tags) do
          fixture("docker", "registry_tags", "small_ubuntu.json")
        end

        before do
          digest_headers["docker_content_digest"] = "nomatch"
          ubuntu_url = "https://registry.hub.docker.com/v2/library/ubuntu/"
          stub_request(:head, /#{Regexp.quote(ubuntu_url)}manifests/)
            .and_return(status: 200, body: "", headers: digest_headers)
        end

        its(:length) { is_expected.to eq(1) }
      end

      context "when the digest matches a tag" do
        before do
          stub_request(:head, repo_url + "manifests/10.04")
            .and_return(status: 404)

          stub_request(:head, repo_url + "manifests/12.04.5")
            .and_return(status: 200, body: "", headers: digest_headers)
        end

        its(:length) { is_expected.to eq(1) }

        describe "the first dependency" do
          subject(:dependency) { dependencies.first }

          let(:expected_requirements) do
            [{
              requirement: nil,
              groups: [],
              file: "digest.yaml",
              source: {
                digest: "18305429afa14ea462f810146ba44d4363ae76e4c8d" \
                        "fc38288cf73aa07485005"
              }
            }]
          end

          it "has the right details" do
            expect(dependency).to be_a(Dependabot::Dependency)
            expect(dependency.name).to eq("ubuntu")
            expect(dependency.version).to eq("18305429afa14ea462f810146ba44d4363ae76e4c8dfc38288cf73aa07485005")
            expect(dependency.requirements).to eq(expected_requirements)
          end
        end
      end
    end

    context "with a tag and digest" do
      subject(:dependency) { dependencies.first }

      let(:podfile_fixture_name) { "digest_and_tag.yaml" }
      let(:registry_tags) { fixture("docker", "registry_tags", "ubuntu.json") }
      let(:digest_headers) do
        JSON.parse(
          fixture("docker", "registry_manifest_headers", "ubuntu_12.04.5.json")
        )
      end

      let(:repo_url) { "https://registry.hub.docker.com/v2/library/ubuntu/" }

      before do
        auth_url = "https://auth.docker.io/token?service=registry.docker.io"
        stub_request(:get, auth_url)
          .and_return(status: 200, body: { token: "token" }.to_json)

        tags_url = repo_url + "tags/list"
        stub_request(:get, tags_url)
          .and_return(status: 200, body: registry_tags)
      end

      it "determines the correct version" do
        expect(dependency).to be_a(Dependabot::Dependency)
        expect(dependency.name).to eq("ubuntu")
        expect(dependency.version).to eq("12.04.5")
        expect(dependency.requirements).to eq(
          [{
            requirement: nil,
            groups: [],
            file: "digest_and_tag.yaml",
            source: {
              tag: "12.04.5",
              digest: "18305429afa14ea462f810146ba44d4363ae76e4c8dfc38288cf73aa07485005"
            }
          }]
        )
      end
    end

    context "with multiple images lines" do
      let(:podfile_fixture_name) { "multiple.yaml" }

      its(:length) { is_expected.to eq(2) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "multiple.yaml",
            source: { tag: "17.04" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("ubuntu")
          expect(dependency.version).to eq("17.04")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end

      describe "the second dependency" do
        subject(:dependency) { dependencies.last }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "multiple.yaml",
            source: { tag: "1.14.2" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("nginx")
          expect(dependency.version).to eq("1.14.2")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end

      context "when the lines are identical" do
        let(:podfile_fixture_name) { "multiple_identical.yaml" }

        its(:length) { is_expected.to eq(1) }

        describe "the first dependency" do
          subject(:dependency) { dependencies.first }

          let(:expected_requirements) do
            [{
              requirement: nil,
              groups: [],
              file: "multiple_identical.yaml",
              source: { tag: "1.14.2" }
            }]
          end

          it "has the right details" do
            expect(dependency).to be_a(Dependabot::Dependency)
            expect(dependency.name).to eq("nginx")
            expect(dependency.version).to eq("1.14.2")
            expect(dependency.requirements).to eq(expected_requirements)
          end
        end
      end
    end

    context "with a v1 dockerhub reference and a tag" do
      let(:podfile_fixture_name) { "v1_tag.yaml" }

      its(:length) { is_expected.to eq(1) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "v1_tag.yaml",
            source: { tag: "17.04" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("myreg/ubuntu")
          expect(dependency.version).to eq("17.04")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end
    end

    context "with a private registry and a tag" do
      let(:podfile_fixture_name) { "private_tag.yaml" }

      its(:length) { is_expected.to eq(1) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "private_tag.yaml",
            source: {
              registry: "registry-host.io:5000",
              tag: "17.04"
            }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("myreg/ubuntu")
          expect(dependency.version).to eq("17.04")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end

      context "when the registry has no port" do
        let(:podfile_fixture_name) { "private_no_port.yaml" }

        its(:length) { is_expected.to eq(1) }

        describe "the first dependency" do
          subject(:dependency) { dependencies.first }

          let(:expected_requirements) do
            [{
              requirement: nil,
              groups: [],
              file: "private_no_port.yaml",
              source: {
                registry: "aws-account-id.dkr.ecr.region.amazonaws.com",
                tag: "17.04"
              }
            }]
          end

          it "has the right details" do
            expect(dependency).to be_a(Dependabot::Dependency)
            expect(dependency.name).to eq("myreg/ubuntu")
            expect(dependency.version).to eq("17.04")
            expect(dependency.requirements).to eq(expected_requirements)
          end
        end
      end
    end

    context "when it has multiple resources" do
      let(:podfile_fixture_name) { "multiple-resources.yaml" }

      its(:length) { is_expected.to eq(2) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: podfile_fixture_name,
            source: {
              tag: "1.2.34"
            }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("nginx")
          expect(dependency.version).to eq("1.2.34")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end

      describe "the second dependency" do
        subject(:dependency) { dependencies.last }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: podfile_fixture_name,
            source: { tag: "20.04.2" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("ubuntu")
          expect(dependency.version).to eq("20.04.2")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end
    end

    context "with multiple dockerfiles" do
      let(:podfiles) { [podfile, podfile2] }
      let(:podfile2) do
        Dependabot::DependencyFile.new(
          name: "custom-name.yaml",
          content: podfile_body2
        )
      end
      let(:podfile_body2) { fixture("kubernetes", "yaml", "namespace.yaml") }

      its(:length) { is_expected.to eq(2) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "pod.yaml",
            source: { tag: "1.14.2" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("nginx")
          expect(dependency.version).to eq("1.14.2")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end

      describe "the second dependency" do
        subject(:dependency) { dependencies.last }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "custom-name.yaml",
            source: { tag: "1.14.2" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("my-repo/nginx")
          expect(dependency.version).to eq("1.14.2")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end
    end

    context "when a YAML file cannot be parsed" do
      let(:unparseable_yaml) do
        <<~YAML
          metadata:
            annotations:
              a.b/c: "true"
             invalid: yaml
        YAML
      end
      let(:unparseable_file) do
        Dependabot::DependencyFile.new(
          name: "unparseable.yaml",
          directory: "/",
          content: unparseable_yaml
        )
      end

      before do
        allow(Dependabot.logger).to receive(:warn)
      end

      context "with a valid Dockerfile" do
        let(:podfiles) { [dockerfile, unparseable_file] }

        it "warns and parses dependencies from the Dockerfile" do
          expect(dependencies.length).to eq(1)
          expect(dependencies.first.name).to eq("ubuntu")
          expect(dependencies.first.version).to eq("17.04")
          expect(Dependabot.logger).to have_received(:warn).with(
            a_string_including("Failed to parse YAML file /unparseable.yaml")
          )
        end
      end

      context "with another valid YAML file" do
        let(:podfiles) { [unparseable_file, valid_file] }
        let(:valid_file) do
          Dependabot::DependencyFile.new(
            name: "valid.yaml",
            directory: "/",
            content: fixture("kubernetes", "yaml", "pod.yaml")
          )
        end

        it "warns and parses dependencies from the valid file" do
          expect(dependencies.length).to eq(1)
          expect(dependencies.first.name).to eq("nginx")
          expect(dependencies.first.version).to eq("1.14.2")
          expect(dependencies.first.requirements).to eq(
            [{
              requirement: nil,
              groups: [],
              file: "valid.yaml",
              source: { tag: "1.14.2" }
            }]
          )
          expect(Dependabot.logger).to have_received(:warn).with(
            a_string_including("Failed to parse YAML file /unparseable.yaml")
          )
        end
      end

      context "without a Dockerfile or parseable YAML file" do
        let(:podfiles) { [unparseable_file] }

        it "warns and returns no dependencies" do
          expect(dependencies).to be_empty
          expect(Dependabot.logger).to have_received(:warn).with(
            a_string_including("Failed to parse YAML file /unparseable.yaml")
          )
        end
      end

      context "with multiple directories" do
        let(:files_by_directory) do
          {
            "/invalid-one" => [
              Dependabot::DependencyFile.new(
                name: "unparseable.yaml",
                directory: "/invalid-one",
                content: unparseable_yaml
              )
            ],
            "/invalid-two" => [
              Dependabot::DependencyFile.new(
                name: "unparseable.yaml",
                directory: "/invalid-two",
                content: unparseable_yaml
              )
            ],
            "/valid" => [
              Dependabot::DependencyFile.new(
                name: "valid.yaml",
                directory: "/valid",
                content: fixture("kubernetes", "yaml", "pod.yaml")
              )
            ]
          }
        end

        it "continues parsing later directories" do
          dependencies_by_directory = files_by_directory.to_h do |directory, directory_files|
            directory_source = source.dup.tap { |configured_source| configured_source.directory = directory }
            directory_dependencies = described_class.new(
              dependency_files: directory_files,
              source: directory_source
            ).parse

            [directory, directory_dependencies]
          end

          expect(dependencies_by_directory.fetch("/invalid-one")).to be_empty
          expect(dependencies_by_directory.fetch("/invalid-two")).to be_empty
          expect(dependencies_by_directory.fetch("/valid").map(&:name)).to eq(["nginx"])
        end
      end
    end
  end

  describe "YAML parse" do
    subject(:dependencies) { helm_parser.parse }

    its(:length) { is_expected.to eq(1) }

    describe "the first dependency" do
      subject(:dependency) { dependencies.first }

      let(:expected_requirements) do
        [{
          requirement: nil,
          groups: [],
          file: "values.yaml",
          source: { registry: "registry.example.com", tag: "1.14.2" }
        }]
      end

      it "has the right details" do
        expect(dependency).to be_a(Dependabot::Dependency)
        expect(dependency.name).to eq("nginx")
        expect(dependency.version).to eq("1.14.2")
        expect(dependency.requirements).to eq(expected_requirements)
      end
    end

    context "with no image" do
      let(:helmfile_fixture_name) { "empty.yaml" }

      its(:length) { is_expected.to eq(0) }
    end

    context "with no tag" do
      let(:helmfile_fixture_name) { "no-tag.yaml" }

      its(:length) { is_expected.to eq(0) }
    end

    context "with templated tags" do
      let(:helmfile_fixture_name) { "templated-tags.yaml" }

      it "ignores tags that require Helm template rendering" do
        expect(dependencies.map { |dependency| [dependency.name, dependency.version] }).to eq(
          [["busybox", "1.36.1"]]
        )
      end
    end

    context "with no registry" do
      let(:helmfile_fixture_name) { "no-registry.yaml" }

      its(:length) { is_expected.to eq(1) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "no-registry.yaml",
            source: { registry: "mcr.microsoft.com", tag: "v1.2.3" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("sql/sql")
          expect(dependency.version).to eq("v1.2.3")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end
    end

    context "with multiple images" do
      let(:helmfile_fixture_name) { "multi-image.yaml" }

      its(:length) { is_expected.to eq(2) }

      describe "the first dependency" do
        subject(:dependency) { dependencies.first }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "multi-image.yaml",
            source: { registry: "burns.azurecr.io", tag: "1.14.2" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("nginx")
          expect(dependency.version).to eq("1.14.2")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end

      describe "the second dependency" do
        subject(:dependency) { dependencies.last }

        let(:expected_requirements) do
          [{
            requirement: nil,
            groups: [],
            file: "multi-image.yaml",
            source: { tag: "18.04" }
          }]
        end

        it "has the right details" do
          expect(dependency).to be_a(Dependabot::Dependency)
          expect(dependency.name).to eq("canonical/ubuntu")
          expect(dependency.version).to eq("18.04")
          expect(dependency.requirements).to eq(expected_requirements)
        end
      end
    end

    context "with images with unparseable versions" do
      let(:helmfile_fixture_name) { "multi-image-with-bad-version.yaml" }

      it "omits the images with unparseable version numbers" do
        expect(dependencies.map(&:version)).to eq(["some-name_123"])
      end
    end
  end

  describe "Kamal YAML parse" do
    subject(:dependencies) { kamal_parser.parse }

    let(:kamal_parser) { described_class.new(dependency_files: kamal_files, source: source) }
    let(:kamal_files) do
      %w(deploy.yml deploy.production.yml).map do |name|
        Dependabot::DependencyFile.new(name: name, content: fixture("kamal", "yaml", name))
      end
    end

    it "parses the accessory images and skips the untagged service image" do
      expect(dependencies.map { |d| [d.name, d.version, d.requirements.first&.fetch(:file)] }).to contain_exactly(
        ["postgres", "17.2", "deploy.yml"],
        ["valkey-io/valkey", "8.0.1", "deploy.yml"],
        ["cloudflare/cloudflared", "2024.12.2", "deploy.production.yml"]
      )
    end
  end
end
