# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/flux_helmrelease/file_updater"
require_common_spec "file_updaters/shared_examples_for_file_updaters"

RSpec.describe Dependabot::FluxHelmrelease::FileUpdater do
  subject(:updater) do
    described_class.new(
      dependency_files: dependency_files,
      dependencies: [dependency],
      credentials: []
    )
  end

  let(:repository_url) { "https://stefanprodan.github.io/podinfo" }
  let(:dependency_files) { [release_file, repository_file] }
  let(:release_file) do
    Dependabot::DependencyFile.new(name: "apps/release.yaml", content: release_content)
  end
  let(:repository_file) do
    Dependabot::DependencyFile.new(name: "sources/podinfo.yaml", content: repository_content)
  end

  let(:repository_content) do
    <<~YAML
      apiVersion: source.toolkit.fluxcd.io/v1
      kind: HelmRepository
      metadata:
        name: podinfo
        namespace: flux-system
      spec:
        url: #{repository_url}
    YAML
  end
  let(:release_content) { helm_release(version: '"6.5.4"') }

  let(:dependency) do
    Dependabot::Dependency.new(
      name: "podinfo",
      version: "6.6.0",
      previous_version: "6.5.4",
      requirements: [requirement("6.6.0")],
      previous_requirements: [requirement("6.5.4")],
      package_manager: "flux_helmrelease"
    )
  end

  def requirement(version, file: "apps/release.yaml", url: repository_url)
    {
      requirement: version,
      file: file,
      groups: [],
      source: { type: "helm_repository", url: url }
    }
  end

  def helm_release(version:, name: "podinfo", chart: "podinfo", comment: "")
    <<~YAML
      apiVersion: helm.toolkit.fluxcd.io/v2
      kind: HelmRelease
      metadata:
        name: #{name}
        namespace: default
      spec:
        interval: 10m
        chart:
          spec:
            chart: #{chart}
            version: #{version}#{comment}
            sourceRef:
              kind: HelmRepository
              name: podinfo
              namespace: flux-system
        values:
          # pinned to 6.5.4 on purpose
          replicaCount: 2
    YAML
  end

  it_behaves_like "a dependency file updater"

  describe "#updated_dependency_files" do
    subject(:updated_files) { updater.updated_dependency_files }

    it "only updates the release" do
      expect(updated_files.map(&:name)).to eq(["apps/release.yaml"])
    end

    it "updates the chart version, preserving everything else" do
      expect(updated_files.first.content).to eq(helm_release(version: '"6.6.0"'))
    end

    context "with an unquoted version followed by a comment" do
      let(:release_content) { helm_release(version: "6.5.4", comment: " # chart version") }

      it "updates the version" do
        expect(updated_files.first.content).to eq(helm_release(version: "6.6.0", comment: " # chart version"))
      end
    end

    context "with a single-quoted version" do
      let(:release_content) { helm_release(version: "'6.5.4'") }

      it "keeps the quotes" do
        expect(updated_files.first.content).to eq(helm_release(version: "'6.6.0'"))
      end
    end

    context "with multiple documents" do
      let(:release_content) do
        [
          helm_release(version: '"6.5.4"'),
          helm_release(version: '"6.5.4"', name: "podinfo-canary"),
          helm_release(version: '"6.5.4"', name: "other", chart: "other-chart")
        ].join("---\n")
      end

      it "updates every release of the chart, and nothing else" do
        expect(updated_files.first.content).to eq(
          [
            helm_release(version: '"6.6.0"'),
            helm_release(version: '"6.6.0"', name: "podinfo-canary"),
            helm_release(version: '"6.5.4"', name: "other", chart: "other-chart")
          ].join("---\n")
        )
      end
    end

    context "when the release pins a different version" do
      let(:release_content) do
        [helm_release(version: '"6.5.4"'), helm_release(version: '"6.6.0"', name: "already-updated")].join("---\n")
      end

      it "only updates releases that pinned the previous version" do
        expect(updated_files.first.content).to eq(
          [helm_release(version: '"6.6.0"'), helm_release(version: '"6.6.0"', name: "already-updated")].join("---\n")
        )
      end
    end

    context "when the release's repository has a different URL" do
      let(:repository_content) { super().sub(repository_url, "https://charts.example.com") }

      it "raises" do
        expect { updated_files }.to raise_error("No files changed!")
      end
    end

    context "with an OCI HelmRepository" do
      let(:repository_content) do
        <<~YAML
          apiVersion: source.toolkit.fluxcd.io/v1
          kind: HelmRepository
          metadata:
            name: podinfo
            namespace: flux-system
          spec:
            type: oci
            url: oci://ghcr.io/stefanprodan/charts
        YAML
      end
      let(:repository_url) { "oci://ghcr.io/stefanprodan/charts/podinfo" }

      def requirement(version, file: "apps/release.yaml", url: repository_url)
        { requirement: version, file: file, groups: [], source: { type: "oci_registry", url: url } }
      end

      it "updates the chart version in the release" do
        expect(updated_files.map(&:name)).to eq(["apps/release.yaml"])
        expect(updated_files.first.content).to eq(helm_release(version: '"6.6.0"'))
      end
    end

    context "with a release that uses a chartRef" do
      def oci_repository(tag)
        <<~YAML
          apiVersion: source.toolkit.fluxcd.io/v1
          kind: OCIRepository
          metadata:
            name: podinfo
            namespace: flux-system
          spec:
            interval: 1h
            url: oci://ghcr.io/stefanprodan/charts/podinfo
            ref:
              tag: #{tag} # pinned
        YAML
      end

      def requirement(version, file: "sources/podinfo.yaml", url: "oci://ghcr.io/stefanprodan/charts/podinfo")
        { requirement: version, file: file, groups: [], source: { type: "oci_registry", url: url } }
      end

      let(:release_content) do
        <<~YAML
          apiVersion: helm.toolkit.fluxcd.io/v2
          kind: HelmRelease
          metadata:
            name: podinfo
            namespace: flux-system
          spec:
            chartRef:
              kind: OCIRepository
              name: podinfo
        YAML
      end
      let(:repository_content) { oci_repository("6.5.4") }

      it "updates the OCIRepository's tag" do
        expect(updated_files.map(&:name)).to eq(["sources/podinfo.yaml"])
        expect(updated_files.first.content).to eq(oci_repository("6.6.0"))
      end

      context "when the new version has build metadata" do
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "podinfo",
            version: "6.6.0+build.1",
            previous_version: "6.5.4",
            requirements: [requirement("6.6.0+build.1")],
            previous_requirements: [requirement("6.5.4")],
            package_manager: "flux_helmrelease"
          )
        end

        it "writes it as an OCI tag" do
          expect(updated_files.first.content).to eq(oci_repository("6.6.0_build.1"))
        end
      end
    end

    context "with releases in several files" do
      let(:other_release_file) do
        Dependabot::DependencyFile.new(name: "clusters/staging/release.yaml", content: helm_release(version: "6.5.4"))
      end
      let(:dependency_files) { [release_file, other_release_file, repository_file] }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "podinfo",
          version: "6.6.0",
          previous_version: "6.5.4",
          requirements: [requirement("6.6.0"), requirement("6.6.0", file: "clusters/staging/release.yaml")],
          previous_requirements: [requirement("6.5.4"), requirement("6.5.4", file: "clusters/staging/release.yaml")],
          package_manager: "flux_helmrelease"
        )
      end

      it "updates each of them" do
        expect(updated_files.map(&:name)).to contain_exactly("apps/release.yaml", "clusters/staging/release.yaml")
        expect(updated_files.last.content).to eq(helm_release(version: "6.6.0"))
      end
    end
  end
end
