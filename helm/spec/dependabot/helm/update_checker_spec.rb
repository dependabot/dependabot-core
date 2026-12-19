# typed: false
# frozen_string_literal: true

# Sorbet cannot resolve the child-context-only latest fixture used by the parent hook.

require "spec_helper"
require "dependabot/credential"
require "dependabot/dependency"
require "dependabot/ecosystem"
require "dependabot/config"
require "dependabot/errors"
require "dependabot/config/update_config"
require "dependabot/helm"
require_common_spec "update_checkers/shared_examples_for_update_checkers"

RSpec.describe Dependabot::Helm::UpdateChecker do
  let(:repo_fixture_name) { "redis.json" }
  let(:repo_tags) { fixture("repo", "search", repo_fixture_name) }
  let(:repo_url) { "https://charts.bitnami.com/bitnami" }
  let(:source) { { tag: version } }
  let(:version) { "17.11.3" }
  let(:dependency_type) { { type: :helm_chart } }
  let(:dependency_name) { "redis" }
  let(:file_name) { "Chart.yaml" }
  let(:username) { "username" }
  let(:password) { "token" }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: version,
      requirements: [{
        requirement: nil,
        groups: [],
        file: file_name,
        source: source,
        metadata: dependency_type
      }],
      package_manager: "helm"
    )
  end
  let(:credentials) do
    [Dependabot::Credential.new(
      {
        "type" => "helm_registry",
        "registry" => repo_url,
        "username" => username,
        "password" => password
      }
    )]
  end
  let(:raise_on_ignored) { false }
  let(:ignored_versions) { [] }
  let(:requirements_update_strategy) { nil }
  let(:checker) do
    described_class.new(
      dependency: dependency,
      dependency_files: [],
      credentials: credentials,
      ignored_versions: ignored_versions,
      raise_on_ignored: raise_on_ignored,
      requirements_update_strategy: requirements_update_strategy
    )
  end

  before do
    allow(Dependabot::Helm::Helpers).to receive(:search_releases)
      .with(dependency_name)
      .and_return(repo_tags)
  end

  it_behaves_like "an update checker"

  describe "#latest_version" do
    subject(:latest_version) { checker.latest_version }

    it { is_expected.to eq(Dependabot::Helm::Version.new("20.11.3")) }

    context "when cooldown removes every newer Helm CLI release" do
      let(:version) { "1.0.0" }
      let(:source) { { registry: repo_url, tag: version } }
      let(:repo_tags) { [{ "version" => "1.1.0" }, { "version" => "1.0.0" }].to_json }
      let(:index_content) do
        <<~YAML
          entries:
            redis:
              - version: 1.1.0
                created: #{Time.now.utc.iso8601}
        YAML
      end
      let(:checker) do
        described_class.new(
          dependency: dependency,
          dependency_files: [],
          credentials: [],
          update_cooldown: Dependabot::Package::ReleaseCooldownOptions.new(default_days: 5)
        )
      end

      before do
        allow(Dependabot::Helm::Helpers).to receive_messages(add_repo: "", update_repo: "")
        allow(Dependabot::Helm::Helpers).to receive(:search_releases)
          .with("charts-bitnami-com-bitnami/redis").and_return(repo_tags)
        stub_request(:get, "https://repo.broadcom.com/bitnami-files/index.yaml")
          .to_return(status: 200, body: index_content)
        stub_request(:get, "#{repo_url}/index.yaml")
          .to_return(status: 200, body: index_content)
      end

      it "returns no update without raising" do
        expect(checker.latest_version).to be_nil
      end
    end

    context "when an ignore condition excludes the latest versions" do
      let(:ignored_versions) { [">= 20.0.0"] }

      it { is_expected.to eq(Dependabot::Helm::Version.new("19.6.4")) }
    end

    context "when the ignore condition is an update-types major bound" do
      # ignored_major_versions generates the "a" pre-release floor, so this is
      # the form a user gets from `update-types: [version-update:semver-major]`
      # rather than one they write by hand.
      let(:ignored_versions) { [">= 19.a"] }

      it { is_expected.to eq(Dependabot::Helm::Version.new("18.19.4")) }
    end

    context "when the ignore condition is an exact version" do
      let(:ignored_versions) { ["20.11.3"] }

      it { is_expected.to eq(Dependabot::Helm::Version.new("20.11.2")) }
    end

    context "when an update-types comma-AND range covers the newer majors" do
      # ignored_minor_versions and ignored_patch_versions generate comma-AND
      # ranges, so Helm::Requirement has to split on the comma rather than choke
      # on it. Both bounds have to bite: 18 through 20 go, and the 17.x releases
      # above the current version stay.
      let(:ignored_versions) { [">= 18.a, < 21"] }

      it { is_expected.to eq(Dependabot::Helm::Version.new("17.17.1")) }
    end

    context "when an update-types comma-AND range covers nothing present" do
      let(:ignored_versions) { ["> 17.11.3, < 17.12"] }

      # Guards against the range over-matching: a parse failure or a dropped
      # upper bound would take the later majors with it.
      it { is_expected.to eq(Dependabot::Helm::Version.new("20.11.3")) }
    end

    context "when every newer version is ignored and raise_on_ignored is set" do
      let(:ignored_versions) { [">= 0"] }
      let(:raise_on_ignored) { true }

      it "raises AllVersionsIgnored" do
        expect { latest_version }.to raise_error(Dependabot::AllVersionsIgnored)
      end
    end

    context "when a newer version survives and raise_on_ignored is set" do
      let(:ignored_versions) { [">= 20.0.0"] }
      let(:raise_on_ignored) { true }

      it { is_expected.to eq(Dependabot::Helm::Version.new("19.6.4")) }
    end

    context "when nothing newer exists and raise_on_ignored is set" do
      let(:version) { "20.11.3" }
      let(:raise_on_ignored) { true }

      # "up to date" must stay distinguishable from "everything was ignored".
      it { is_expected.to be_nil }
    end

    context "when a later source still has a version the first one ignored" do
      # The helm CLI search runs first and falls through to index.yaml when it
      # comes up empty. Its list can be narrower than the index's, so an ignore
      # rule wiping out everything it saw must not end the search: index.yaml
      # still has 20.11.3, which no rule here excludes.
      let(:repo_tags) { [{ "name" => "redis", "version" => "18.0.0", "app_version" => "7.2.0" }].to_json }
      let(:source) { { registry: repo_url, tag: version } }
      let(:ignored_versions) { [">= 18.0.0, < 19.0.0"] }
      let(:raise_on_ignored) { true }
      let(:credentials) { [] }

      before do
        # A registry in the source makes the CLI search repo-qualified, so the
        # outer stub's exact chart-name match no longer applies.
        allow(Dependabot::Helm::Helpers).to receive(:search_releases)
          .with(anything)
          .and_return(repo_tags)

        stub_request(:get, "#{repo_url}/index.yaml")
          .to_return(status: 200, body: fixture("helm", "registry", "bitnami.yaml"))
      end

      it { is_expected.to eq(Dependabot::Helm::Version.new("20.11.3")) }
    end

    context "when the helm CLI search returns a pre-release above the latest release" do
      let(:repo_tags) do
        [
          { "name" => "redis", "version" => "20.11.3" },
          { "name" => "redis", "version" => "21.0.0-beta.1" }
        ].to_json
      end

      it { is_expected.to eq(Dependabot::Helm::Version.new("20.11.3")) }
    end

    context "when dependency is a docker image" do
      let(:dependency_type) { { type: :docker_image } }
      let(:repo_fixture_name) { "ubuntu_no_latest.json" }
      let(:dependency_name) { "ubuntu" }
      let(:version) { "17.04" }
      let(:repo_tags) { fixture("docker", "registry_tags", repo_fixture_name) }
      let(:repo_url) { "https://registry.hub.docker.com/v2/library/ubuntu/" }

      before do
        auth_url = "https://auth.docker.io/token?service=registry.docker.io"
        stub_request(:get, auth_url)
          .and_return(status: 200, body: { token: "token" }.to_json)

        stub_request(:get, repo_url + "tags/list")
          .and_return(status: 200, body: repo_tags)

        # The merged Docker UpdateChecker first issues a HEAD request per tag to
        # detect single-platform images (single_platform_image?) before its
        # digest-content check, and otherwise GETs the manifest to compare
        # platform digests (same_image_contents?). ubuntu:#{version} is a
        # single-platform image, so report a non-manifest-list media type for
        # both requests, keeping those checks no-ops so version selection
        # proceeds from the tags alone.
        stub_request(:head, %r{#{Regexp.escape(repo_url)}manifests/.+})
          .and_return(
            status: 200,
            headers: { "Content-Type" => "application/vnd.docker.distribution.manifest.v2+json" }
          )
        stub_request(:get, repo_url + "manifests/#{version}")
          .and_return(
            status: 200,
            body: { mediaType: "application/vnd.docker.distribution.manifest.v2+json" }.to_json
          )
      end

      it { is_expected.to eq(Dependabot::Helm::Version.new("17.10")) }

      context "when the docker image is can't be updated" do
        let(:version) { "latest" }

        it { is_expected.to be_nil }
      end

      context "when the image name already includes its registry host" do
        let(:dependency_name) { "quay.io/library/ubuntu" }
        let(:source) { { registry: "quay.io", tag: version } }
        let(:version) { "v1.3.5" }
        let(:repo_url) { "https://quay.io/v2/library/ubuntu/" }
        let(:repo_tags) { { name: "library/ubuntu", tags: %w(v1.3.5 v1.4.0 v1.5.0) }.to_json }

        before do
          # A registry answers 404 for a repository path that starts with its own host name
          stub_request(:get, "https://quay.io/v2/quay.io/library/ubuntu/tags/list")
            .and_return(status: 404, body: { errors: [{ code: "NAME_UNKNOWN" }] }.to_json)
        end

        it "asks the registry for the repository without its host name" do
          expect(latest_version).to eq(Dependabot::Helm::Version.new("1.5.0"))
        end

        it "keeps the tag as the registry publishes it" do
          expect(latest_version.to_s).to eq("v1.5.0")
        end

        it "proposes the published tag as the new version and requirement" do
          updated = checker.updated_dependencies(requirements_to_unlock: :own).first

          expect([updated.version, updated.previous_version, updated.requirements.first[:requirement]])
            .to eq(%w(v1.5.0 v1.3.5 v1.5.0))
        end
      end

      context "when cooldown patterns name the registry host" do
        let(:dependency_name) { "quay.io/library/ubuntu" }
        let(:source) { { registry: "quay.io", tag: version } }
        let(:version) { "v1.3.5" }
        let(:repo_url) { "https://quay.io/v2/library/ubuntu/" }
        let(:repo_tags) { { name: "library/ubuntu", tags: %w(v1.3.5 v1.4.0 v1.5.0) }.to_json }
        let(:cooldown_options) { { default_days: 5, include: include_patterns, exclude: exclude_patterns } }
        let(:include_patterns) { ["quay.io/*"] }
        let(:exclude_patterns) { [] }
        let(:cooldown_checker) do
          described_class.new(
            dependency: dependency,
            dependency_files: [],
            credentials: credentials,
            ignored_versions: ignored_versions,
            raise_on_ignored: raise_on_ignored,
            update_cooldown: Dependabot::Package::ReleaseCooldownOptions.new(**cooldown_options)
          )
        end
        let(:delegated_cooldown) do
          received = nil
          allow(Dependabot::UpdateCheckers).to receive(:for_package_manager).and_call_original
          allow(Dependabot::UpdateCheckers).to receive(:for_package_manager).with("docker").and_wrap_original do |m, *a|
            klass = m.call(*a)
            allow(klass).to receive(:new).and_wrap_original do |new, **kwargs|
              received = kwargs[:update_cooldown]
              new.call(**kwargs)
            end
            klass
          end
          cooldown_checker.send(:latest_version)
          received
        end

        before do
          stub_request(:get, %r{quay\.io/v2/.*})
            .and_return(status: 200, body: repo_tags)
        end

        it "applies cooldown when the original name matches an include pattern" do
          expect(delegated_cooldown&.default_days).to eq(5)
        end

        context "when the original name matches an exclude pattern" do
          let(:include_patterns) { [] }
          let(:exclude_patterns) { ["quay.io/*"] }

          it "does not delegate a cooldown" do
            expect(delegated_cooldown).to be_nil
          end
        end
      end

      context "when the tag has a variant suffix" do
        let(:version) { "17.04-alpine" }
        let(:repo_tags) { { name: "library/ubuntu", tags: %w(17.04-alpine 17.10-alpine 17.10 18.04) }.to_json }

        it "keeps the suffix" do
          expect(latest_version.to_s).to eq("17.10-alpine")
        end
      end
    end

    context "when oci is not in repo" do
      before do
        allow(checker).to receive(:fetch_releases_with_helm_cli)
          .with(dependency_name, "oci---registry-sweet-security-helm", repo_url)
          .and_return(nil)
        allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
          .with("registry.sweet.security/helm/frontierchart")
          .and_return(
            "1.0.119807+c2277fddd003556d4982b86ef4e77fc84a41ed79\n1.0.124446+3123f85bdf6d8309d3d601938564a996f5cad238"
          )
        allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
          .and_return({ config: { mediaType: "application/vnd.cncf.helm.config.v1+json" } }.to_json)
      end

      let(:credentials) { [] }
      let(:version) { "1.0.119807+c2277fddd003556d4982b86ef4e77fc84a41ed79" }
      let(:dependency_name) { "frontierchart" }
      let(:repo_url) { "oci://registry.sweet.security/helm" }
      let(:source) { { tag: version, registry: "oci://registry.sweet.security/helm" } }

      it "returns the latest version" do
        expect(checker.latest_version).to eq(
          Dependabot::Helm::Version.new("1.0.124446+3123f85bdf6d8309d3d601938564a996f5cad238")
        )
      end

      context "when tags include non-version tags like SHA256 hashes and metadata files" do
        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("registry.sweet.security/helm/frontierchart")
            .and_return(
              "1.0.119807+c2277fddd003556d4982b86ef4e77fc84a41ed79\n" \
              "1.0.124446+3123f85bdf6d8309d3d601938564a996f5cad238\n" \
              "sha256-bbccb29e4f20037bc6c3319199138172c044d29c514431a11f0f2bfd9b694d6d\n" \
              "sha256-bbccb29e4f20037bc6c3319199138172c044d29c514431a11f0f2bfd9b694d6d.att\n" \
              "sha256-bbccb29e4f20037bc6c3319199138172c044d29c514431a11f0f2bfd9b694d6d.sig\n" \
              "sha256-bbccb29e4f20037bc6c3319199138172c044d29c514431a11f0f2bfd9b694d6d.metadata\n" \
              "1.1.0"
            )
        end

        it "filters out non-version tags and returns the latest valid version" do
          expect(checker.latest_version).to eq(
            Dependabot::Helm::Version.new("1.1.0")
          )
        end
      end

      {
        "builds of the next minor" => "2.6.0-main-8a71677fb8af\nv2.6.0-main-8a71677fb8af",
        "a release candidate" => "2.6.0-rc.1",
        "a build of the next patch" => "2.5.3-44.e3b4439",
        "a build of the latest release" => "2.5.2-3.b36e1c7"
      }.each do |shape, pre_releases|
        context "when the newest tags are #{shape}" do
          # Helm::Version drops or folds in the suffix, so without the filter each of
          # these outranks 2.5.2 and is written back as a version that was never published.
          let(:version) { "2.3.1" }

          before do
            allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
              .with("registry.sweet.security/helm/frontierchart")
              .and_return("2.3.1\n2.5.2\n#{pre_releases}")
          end

          it "returns the latest release" do
            expect(checker.latest_version).to eq(Dependabot::Helm::Version.new("2.5.2"))
          end
        end
      end

      context "when only a pre-release is published above the current version" do
        let(:raise_on_ignored) { true }

        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("registry.sweet.security/helm/frontierchart")
            .and_return("1.0.119807+c2277fddd003556d4982b86ef4e77fc84a41ed79\n1.0.130000-beta.1")
          stub_request(:get, "https://registry.sweet.security/helm/index.yaml").to_return(status: 404)
        end

        # A pre-release is not a newer version, so there is nothing to ignore either.
        it "returns nil without raising AllVersionsIgnored" do
          expect(checker.latest_version).to be_nil
        end
      end
    end

    context "when an OCI chart has a date-style tag alongside semantic versions" do
      let(:credentials) { [] }
      let(:dependency_name) { "karpenter" }
      let(:version) { "1.8.1" }
      let(:repo_url) { "oci://public.ecr.aws/karpenter" }
      let(:source) { { tag: version, registry: repo_url } }
      let(:chart_manifest) do
        {
          config: { mediaType: "application/vnd.cncf.helm.config.v1+json" },
          annotations: { "org.opencontainers.image.created" => "2020-01-01T00:00:00Z" }
        }.to_json
      end
      let(:image_manifest) do
        {
          config: { mediaType: "application/vnd.docker.container.image.v1+json" },
          annotations: { "org.opencontainers.image.created" => "2020-01-01T00:00:00Z" }
        }.to_json
      end

      before do
        allow(checker).to receive(:fetch_releases_with_helm_cli).and_return(nil)
        allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
          .with("public.ecr.aws/karpenter/karpenter")
          .and_return("1.8.1\n1.8.3\n20221219")
        allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
          .with("public.ecr.aws/karpenter/karpenter", "20221219").and_return(image_manifest)
        allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
          .with("public.ecr.aws/karpenter/karpenter", "1.8.3").and_return(chart_manifest)
      end

      it "skips the non-chart image and selects the latest chart version" do
        expect(latest_version).to eq(Dependabot::Helm::Version.new("1.8.3"))
      end

      context "when a wildcard lower bound is stronger than a numeric bound" do
        let(:version) { ">=2.0.0 >=3.x" }
        let(:chart_manifest) do
          { config: { mediaType: "application/vnd.cncf.helm.config.v1+json" } }.to_json
        end

        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter").and_return("2.5.0")
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "2.5.0").and_return(chart_manifest)
        end

        it "does not propose a chart below the effective lower bound" do
          expect(checker.can_update?(requirements_to_unlock: :none)).to be(false)
        end
      end

      context "when merged chart requirements include a multi-component wildcard" do
        let(:dependency) do
          requirements = ["1.0.0", ">=2.0.0 >=3.x.x"].map do |requirement|
            {
              requirement: nil,
              groups: [],
              file: file_name,
              source: { tag: requirement, registry: repo_url },
              metadata: dependency_type
            }
          end
          Dependabot::Dependency.new(
            name: dependency_name,
            version: "1.0.0",
            requirements: requirements,
            package_manager: "helm"
          )
        end
        let(:chart_manifest) do
          { config: { mediaType: "application/vnd.cncf.helm.config.v1+json" } }.to_json
        end

        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter").and_return("2.5.0")
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "2.5.0").and_return(chart_manifest)
        end

        it "preserves the stronger wildcard-derived floor" do
          expect(checker.updated_requirements.last.requirement).to eq(">=2.0.0 >=3.x.x")
        end
      end

      context "when a prerelease identifier contains x" do
        let(:version) { "1.9.0-exp.1" }
        let(:chart_manifest) do
          { config: { mediaType: "application/vnd.cncf.helm.config.v1+json" } }.to_json
        end

        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter")
            .and_return("1.9.0-exp.2\n1.9.0")
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", anything).and_return(chart_manifest)
        end

        it "does not interpret the prerelease identifier as a wildcard" do
          expect(latest_version.to_s).to eq("1.9.0")
        end
      end

      context "when OCI tags include a version alias with a prefix" do
        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter")
            .and_return("release-1.9.0\nv1.8.3")
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", anything).and_return(chart_manifest)
        end

        it "ignores the prefixed alias and preserves the v-prefixed chart tag" do
          expect(latest_version.to_s).to eq("v1.8.3")
          expect(Dependabot::Helm::Helpers)
            .not_to have_received(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "release-1.9.0")
        end
      end

      context "when an OCI tag uses an uppercase v prefix" do
        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter").and_return("V1.9.0")
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "V1.9.0").and_return(chart_manifest)
        end

        it "does not select a tag that cannot be written as a Helm constraint" do
          expect(latest_version).to be_nil
        end
      end

      context "when a candidate manifest is malformed" do
        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "20221219").and_return("not json")
        end

        it "continues scanning for a valid chart manifest" do
          expect(latest_version).to eq(Dependabot::Helm::Version.new("1.8.3"))
        end
      end

      context "when the newer prerelease tag is a chart and the stable tag is an image" do
        let(:version) { "1.9.0-beta.0" }
        let(:chart_manifest) do
          { config: { mediaType: "application/vnd.cncf.helm.config.v1+json" } }.to_json
        end

        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter")
            .and_return("1.9.0-beta.1\n1.9.0")
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "1.9.0-beta.1").and_return(chart_manifest)
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "1.9.0")
            .and_return(image_manifest)
        end

        it "preserves the prerelease version from the chart tag" do
          expect(latest_version.to_s).to eq("1.9.0-beta.1")
        end

        it "writes the prerelease version into the chart requirement" do
          expect(checker.updated_requirements.first[:requirement]).to eq("1.9.0-beta.1")
        end
      end

      context "when both stable and prerelease tags are charts" do
        let(:chart_manifest) do
          { config: { mediaType: "application/vnd.cncf.helm.config.v1+json" } }.to_json
        end

        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter")
            .and_return("1.9.0-beta.1\n1.9.0")
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "1.9.0-beta.1").and_return(chart_manifest)
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "1.9.0").and_return(chart_manifest)
        end

        it "prefers the stable chart over the prerelease" do
          expect(latest_version.to_s).to eq("1.9.0")
        end
      end

      context "when upgrading an installed prerelease chart" do
        let(:version) { "1.9.0-beta.1" }
        let(:chart_manifest) do
          { config: { mediaType: "application/vnd.cncf.helm.config.v1+json" } }.to_json
        end

        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter")
            .and_return("1.9.0-beta.2\n1.9.0")
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "1.9.0-beta.2").and_return(chart_manifest)
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "1.9.0").and_return(chart_manifest)
        end

        it "selects the final release over the installed prerelease" do
          expect(latest_version.to_s).to eq("1.9.0")
        end

        it "reports the final release as an update" do
          expect(checker.can_update?(requirements_to_unlock: :own)).to be(true)
        end

        context "when only a later prerelease exists" do
          before do
            allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
              .with("public.ecr.aws/karpenter/karpenter")
              .and_return("1.9.0-beta.2")
            allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
              .with("public.ecr.aws/karpenter/karpenter", "1.9.0-beta.2").and_return(chart_manifest)
          end

          it "selects and reports the later prerelease as an update" do
            expect(latest_version.to_s).to eq("1.9.0-beta.2")
            expect(checker.can_update?(requirements_to_unlock: :own)).to be(true)
          end
        end
      end

      context "when upgrading an installed numeric prerelease chart" do
        let(:version) { "1.9.0-1" }
        let(:chart_manifest) do
          { config: { mediaType: "application/vnd.cncf.helm.config.v1+json" } }.to_json
        end

        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", anything).and_return(chart_manifest)
        end

        context "when the final release exists" do
          before do
            allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
              .with("public.ecr.aws/karpenter/karpenter")
              .and_return("1.9.0-2\n1.9.0")
          end

          it "selects the final release over the installed prerelease" do
            expect(latest_version.to_s).to eq("1.9.0")
          end
        end

        context "when only a later prerelease exists" do
          before do
            allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
              .with("public.ecr.aws/karpenter/karpenter")
              .and_return("1.9.0-2")
          end

          it "selects the later prerelease" do
            expect(latest_version.to_s).to eq("1.9.0-2")
          end
        end
      end

      context "when a stable lower bound is stronger than a prerelease bound" do
        let(:version) { ">=1.9.0 >=1.9.0-beta.1" }
        let(:chart_manifest) do
          { config: { mediaType: "application/vnd.cncf.helm.config.v1+json" } }.to_json
        end

        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter")
            .and_return("1.9.0-beta.2")
        end

        it "does not use the weaker prerelease bound as the installed version" do
          expect(Dependabot::Helm::Helpers).not_to receive(:fetch_tags_with_release_date_using_oci)

          expect(latest_version).to be_nil
        end
      end

      context "when merged requirements include stable and prerelease pins" do
        let(:dependency) do
          constraints = ["1.9.0", "1.9.0-beta.1"]
          requirements = constraints.map.with_index do |constraint, index|
            {
              requirement: nil,
              groups: [],
              file: index.zero? ? "Chart.yaml" : "sub/Chart.yaml",
              source: { tag: constraint, registry: repo_url },
              metadata: dependency_type
            }
          end

          Dependabot::Dependency.new(
            name: dependency_name,
            version: "1.9.0-beta.1",
            requirements: requirements,
            package_manager: "helm"
          )
        end
        let(:chart_manifest) do
          { config: { mediaType: "application/vnd.cncf.helm.config.v1+json" } }.to_json
        end

        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter")
            .and_return("1.9.0-beta.2")
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "1.9.0-beta.2").and_return(chart_manifest)
        end

        context "when the prerelease pin omits trailing release zeros" do
          let(:dependency) do
            constraints = ["1.9.0", "1.9-beta.1"]
            requirements = constraints.map.with_index do |constraint, index|
              {
                requirement: nil,
                groups: [],
                file: index.zero? ? "Chart.yaml" : "sub/Chart.yaml",
                source: { tag: constraint, registry: repo_url },
                metadata: dependency_type
              }
            end

            Dependabot::Dependency.new(
              name: dependency_name,
              version: "1.9-beta.1",
              requirements: requirements,
              package_manager: "helm"
            )
          end

          before do
            allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
              .with("public.ecr.aws/karpenter/karpenter")
              .and_return("1.9.0-beta.2")
            allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
              .with("public.ecr.aws/karpenter/karpenter", "1.9.0-beta.2").and_return(chart_manifest)
          end

          it "updates the prerelease occurrence and preserves the stable pin" do
            updated = checker.updated_requirements

            expect(updated.map { |req| [req.source_string("tag"), req[:requirement]] })
              .to contain_exactly(["1.9.0", "1.9.0"], ["1.9-beta.1", "1.9.0-beta.2"])
          end
        end

        it "updates only the prerelease pin" do
          expect(latest_version.to_s).to eq("1.9.0-beta.2")

          updated = checker.updated_requirements
          expect(updated.map { |req| [req.source_string("tag"), req[:requirement]] })
            .to contain_exactly(["1.9.0", "1.9.0"], ["1.9.0-beta.1", "1.9.0-beta.2"])
        end
      end

      context "when a later prerelease is newer than a merged stable pin" do
        let(:dependency) do
          requirements = ["1.9.0", "1.10.0-beta.1"].map do |constraint|
            {
              requirement: nil,
              groups: [],
              file: "Chart.yaml",
              source: { tag: constraint, registry: repo_url },
              metadata: dependency_type
            }
          end

          Dependabot::Dependency.new(
            name: dependency_name,
            version: "1.9.0",
            requirements: requirements,
            package_manager: "helm"
          )
        end
        let(:chart_manifest) do
          { config: { mediaType: "application/vnd.cncf.helm.config.v1+json" } }.to_json
        end

        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter")
            .and_return("1.10.0-beta.2")
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "1.10.0-beta.2").and_return(chart_manifest)
        end

        it "does not replace the stable occurrence with a prerelease from another release" do
          updated = checker.updated_requirements

          expect(updated.map { |req| [req.source_string("tag"), req[:requirement]] })
            .to contain_exactly(["1.9.0", "1.9.0"], ["1.10.0-beta.1", "1.10.0-beta.2"])
        end
      end

      context "when an exclusion contains a prerelease below a stable floor" do
        let(:version) { ">=1.9.0 !=1.9.0-beta.1" }
        let(:chart_manifest) do
          { config: { mediaType: "application/vnd.cncf.helm.config.v1+json" } }.to_json
        end

        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter")
            .and_return("1.9.0-beta.2")
        end

        it "does not treat the excluded prerelease as the installed version" do
          expect(Dependabot::Helm::Helpers).not_to receive(:fetch_tags_with_release_date_using_oci)

          expect(latest_version).to be_nil
          expect(Dependabot::Helm::Helpers)
            .to have_received(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter")
            .once
        end
      end

      context "when the installed stable chart has version-like build metadata" do
        let(:version) { "1.9.0+1.9.0-beta.1" }
        let(:chart_manifest) do
          { config: { mediaType: "application/vnd.cncf.helm.config.v1+json" } }.to_json
        end

        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter")
            .and_return("1.9.0-beta.2")
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "1.9.0-beta.2").and_return(chart_manifest)
        end

        it "does not treat build metadata as an installed prerelease" do
          expect(latest_version).to be_nil
        end
      end

      context "when a numeric prerelease follows an installed stable chart" do
        let(:version) { "1.9.0" }
        let(:chart_manifest) do
          { config: { mediaType: "application/vnd.cncf.helm.config.v1+json" } }.to_json
        end

        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter")
            .and_return("1.9.0-1")
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "1.9.0-1").and_return(chart_manifest)
        end

        it "does not treat the prerelease as newer than the stable chart" do
          expect(latest_version).to be_nil
        end
      end

      context "when the only chart update is ignored and image tags remain" do
        let(:ignored_versions) { ["1.8.3"] }
        let(:raise_on_ignored) { true }

        it "raises AllVersionsIgnored for the chart" do
          expect { latest_version }.to raise_error(Dependabot::AllVersionsIgnored)
        end
      end

      context "when the only OCI chart is in cooldown" do
        let(:chart_manifest) do
          {
            config: { mediaType: "application/vnd.cncf.helm.config.v1+json" },
            annotations: { "org.opencontainers.image.created" => (Time.now + 1).utc.iso8601 }
          }.to_json
        end

        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter")
            .and_return("1.8.1\n1.8.3")
          stub_request(:get, "https://public.ecr.aws/karpenter/index.yaml")
            .to_return(status: 200, body: { entries: { karpenter: [{ version: "2.0.0" }] } }.to_yaml)
        end

        it "does not bypass cooldown by falling back to the index" do
          cooldown_checker = described_class.new(
            dependency: dependency,
            dependency_files: [],
            credentials: credentials,
            update_cooldown: Dependabot::Package::ReleaseCooldownOptions.new(default_days: 5)
          )
          allow(cooldown_checker).to receive(:fetch_releases_with_helm_cli).and_return(nil)
          expect(cooldown_checker).not_to receive(:fetch_releases_from_index)

          expect(cooldown_checker.latest_version).to be_nil
        end
      end

      context "when candidate tags are prereleases" do
        let(:version) { "1.8.3-beta.0" }

        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter")
            .and_return("1.8.3-beta.1\n1.8.3-beta.2")
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "1.8.3-beta.1").and_return(chart_manifest)
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "1.8.3-beta.2").and_return(chart_manifest)
        end

        context "when the installed chart is stable" do
          let(:version) { "1.8.1" }

          it "does not propose a prerelease" do
            expect(latest_version).to be_nil
          end
        end

        it "selects the highest prerelease version" do
          expect(latest_version.to_s).to eq("1.8.3-beta.2")

          expect(Dependabot::Helm::Helpers)
            .to have_received(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "1.8.3-beta.2")
        end
      end

      context "when prerelease tags contain numeric-looking identifiers" do
        let(:version) { "1.9.0-beta1" }

        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter")
            .and_return("1.9.0-beta2\n1.9.0-beta10")
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", anything).and_return(chart_manifest)
        end

        it "uses Helm prerelease ordering and returns the original tag" do
          expect(latest_version.to_s).to eq("1.9.0-beta2")
        end
      end

      context "when semantic and lenient tags are mixed" do
        let(:version) { "1.9.0-beta1" }

        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter")
            .and_return("1.9.0-beta2\n1.9.0.0-beta3\nv1.9.0-beta10")
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "1.9.0-beta2").and_return(chart_manifest)
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "1.9.0.0-beta3").and_return(image_manifest)
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "v1.9.0-beta10").and_return(chart_manifest)
        end

        it "uses a consistent ordering across tag formats" do
          expect(latest_version.to_s).to eq("1.9.0-beta2")
        end
      end

      context "when ignored tags would otherwise fill the scan limit" do
        let(:ignored_versions) { [">= 2.0.0"] }

        before do
          tags = (1..20).map { |number| "2.0.#{number}" }
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter")
            .and_return((tags + ["1.8.3"]).join("\n"))
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", anything).and_return(chart_manifest)
        end

        it "checks non-ignored tags before using remaining probes for ignored tags" do
          expect(latest_version.to_s).to eq("1.8.3")
          expect(Dependabot::Helm::Helpers)
            .to have_received(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "1.8.3").once
        end
      end

      context "when the highest tag is a manifest list" do
        let(:image_manifest) { { schemaVersion: 2, manifests: [] }.to_json }

        it { is_expected.to eq(Dependabot::Helm::Version.new("1.8.3")) }
      end

      context "when the highest tag is an artifact manifest" do
        let(:image_manifest) { { mediaType: "application/vnd.oci.artifact.manifest.v1+json", blobs: [] }.to_json }

        it { is_expected.to eq(Dependabot::Helm::Version.new("1.8.3")) }
      end

      context "when the highest tag has an unknown manifest media type" do
        let(:image_manifest) do
          {
            schemaVersion: 2,
            mediaType: "application/example.unknown",
            config: { mediaType: "application/vnd.cncf.helm.config.v1+json" }
          }.to_json
        end

        it { is_expected.to eq(Dependabot::Helm::Version.new("1.8.3")) }
      end

      context "when the highest tag has an unsupported manifest schema version" do
        let(:image_manifest) do
          {
            schemaVersion: 1,
            config: { mediaType: "application/vnd.cncf.helm.config.v1+json" }
          }.to_json
        end

        it { is_expected.to eq(Dependabot::Helm::Version.new("1.8.3")) }
      end

      context "when the date-style tag is a chart" do
        let(:image_manifest) { chart_manifest }

        it { is_expected.to eq(Dependabot::Helm::Version.new("20221219")) }
      end

      context "when cooldown is enabled" do
        let(:checker) do
          described_class.new(
            dependency: dependency,
            dependency_files: [],
            credentials: credentials,
            update_cooldown: Dependabot::Package::ReleaseCooldownOptions.new(default_days: 5)
          )
        end

        it "checks the chart manifests at the same repository path" do
          expect(latest_version).to eq(Dependabot::Helm::Version.new("1.8.3"))
          expect(Dependabot::Helm::Helpers)
            .to have_received(:fetch_tags_with_release_date_using_oci).exactly(2).times
        end

        context "when the newest tags are in cooldown" do
          before do
            tags = (1..21).map { |number| "1.9.#{number}" }
            allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
              .with("public.ecr.aws/karpenter/karpenter")
              .and_return(tags.join("\n"))
            allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci) do |_repo, tag|
              created_at = tag == "1.9.1" ? (Time.now.utc - (60 * 24 * 60 * 60)) : (Time.now.utc + (24 * 60 * 60))
              {
                config: { mediaType: "application/vnd.cncf.helm.config.v1+json" },
                annotations: { "org.opencontainers.image.created" => created_at.iso8601 }
              }.to_json
            end
          end

          it "continues scanning until it finds a chart outside cooldown" do
            expect(latest_version).to eq(Dependabot::Helm::Version.new("1.9.1"))
          end
        end

        context "when a non-chart image has no release date" do
          let(:image_manifest) do
            { config: { mediaType: "application/vnd.docker.container.image.v1+json" } }.to_json
          end
          let(:chart_manifest) do
            {
              config: { mediaType: "application/vnd.cncf.helm.config.v1+json" },
              annotations: { "org.opencontainers.image.created" => (Time.now + 1).utc.iso8601 }
            }.to_json
          end

          before do
            stub_request(:get, "https://public.ecr.aws/karpenter/index.yaml").to_return(status: 404)
          end

          it "does not allow the non-chart tag to bypass cooldown for charts" do
            expect(latest_version).to be_nil
          end
        end

        context "when a failed tag is followed by a chart in cooldown" do
          let(:chart_manifest) do
            {
              config: { mediaType: "application/vnd.cncf.helm.config.v1+json" },
              annotations: { "org.opencontainers.image.created" => (Time.now.utc + 1).iso8601 }
            }.to_json
          end

          before do
            allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
              .with("public.ecr.aws/karpenter/karpenter")
              .and_return("1.8.4\n1.8.3")
            allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
              .with("public.ecr.aws/karpenter/karpenter", "1.8.4")
              .and_raise(
                Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: "fetch failed", error_context: {})
              )
            allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
              .with("public.ecr.aws/karpenter/karpenter", "1.8.3").and_return(chart_manifest)
            stub_request(:get, "https://public.ecr.aws/karpenter/index.yaml").to_return(status: 404)
          end

          it "returns no update after verifying the chart candidate is in cooldown" do
            expect(latest_version).to be_nil
          end
        end

        context "when manifest fetches fail for a long tag list" do
          before do
            tags = (1..171).map { |number| "1.9.#{number}" }
            allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
              .with("public.ecr.aws/karpenter/karpenter")
              .and_return(tags.join("\n"))
            allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
              .with("public.ecr.aws/karpenter/karpenter", anything)
              .and_raise(
                Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: "unauthorized", error_context: {})
              )
          end

          it "surfaces the fetch error after reaching the scan limit" do
            expect { latest_version }.to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed)
            expect(Dependabot::Helm::Helpers)
              .to have_received(:fetch_tags_with_release_date_using_oci).exactly(150).times
          end
        end
      end

      context "when fetching the highest manifest fails" do
        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "20221219")
            .and_raise(
              Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: "fetch failed", error_context: {})
            )
        end

        it "continues scanning for a valid chart manifest" do
          expect(latest_version).to eq(Dependabot::Helm::Version.new("1.8.3"))
        end
      end

      context "when the candidate has build metadata" do
        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .and_return("1.8.1\n1.8.3_build")
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", "1.8.3_build").and_return(chart_manifest)
        end

        it { is_expected.to eq(Dependabot::Helm::Version.new("1.8.3+build")) }
      end

      context "when every newer tag is a non-chart artifact" do
        let(:chart_manifest) { image_manifest }
        let(:image_manifest) do
          { config: { mediaType: "application/vnd.docker.container.image.v1+json" } }.to_json
        end

        before do
          stub_request(:get, "https://public.ecr.aws/karpenter/index.yaml")
            .to_return(status: 200, body: { entries: { karpenter: [{ version: "2.0.0" }] } }.to_yaml)
        end

        it "does not use the index after exhausting non-chart OCI tags" do
          expect(latest_version).to be_nil
        end
      end

      context "when OCI tags contain no newer candidate" do
        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter")
            .and_return("1.8.1")
          stub_request(:get, "https://public.ecr.aws/karpenter/index.yaml")
            .to_return(status: 200, body: { "entries" => { "karpenter" => [{ "version" => "2.0.0" }] } }.to_yaml)
        end

        it "does not fall back to unverified index versions" do
          expect(latest_version).to be_nil
        end
      end

      context "when the OCI repository has more than 150 candidate tags" do
        let(:image_manifest) { { config: { mediaType: "application/vnd.docker.container.image.v1+json" } }.to_json }
        let(:checker) do
          described_class.new(
            dependency: dependency,
            dependency_files: [],
            credentials: credentials,
            update_cooldown: Dependabot::Package::ReleaseCooldownOptions.new(default_days: 5)
          )
        end

        before do
          tags = (1..171).map { |number| "1.9.#{number}" }
          allow(Dependabot::Helm::Helpers).to receive(:fetch_oci_tags)
            .with("public.ecr.aws/karpenter/karpenter")
            .and_return(tags.join("\n"))
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with("public.ecr.aws/karpenter/karpenter", anything)
            .and_return(image_manifest)
          allow(Dependabot.logger).to receive(:debug)
          stub_request(:get, "https://public.ecr.aws/karpenter/index.yaml").to_return(status: 404)
        end

        it "limits manifest checks to 150 tags" do
          expect(latest_version).to be_nil
          expect(Dependabot::Helm::Helpers)
            .to have_received(:fetch_tags_with_release_date_using_oci).exactly(150).times
          expect(Dependabot.logger).to have_received(:debug)
            .with("No Helm chart found among the 150 newest OCI tags")
        end
      end
    end
  end

  describe "#can_update?" do
    subject { checker.can_update?(requirements_to_unlock: :own) }

    context "when the dependency is outdated" do
      let(:version) { "17.04" }

      it { is_expected.to be_truthy }
    end

    context "when the dependency is up-to-date" do
      let(:version) { "20.11.3" }

      it { is_expected.to be_falsey }
    end

    context "when the version is numeric" do
      let(:version) { "1234567890" }

      it { is_expected.to be_falsey }
    end

    context "when a bare dependency-name ignore rule covers everything" do
      # IgnoreCondition expands `dependency-name:` with no versions or
      # update-types to ALL_VERSIONS, and Base short-circuits on
      # `ignore_requirements.include?(requirement_class.new(">= 0"))`. Building
      # that list from Helm::Requirement instead puts a Helm::Version up against
      # a plain Gem::Version there, which Helm::Version#<=>'s sig rejects, so
      # this guards that #ignore_requirements keeps returning the registered
      # class. The filtering itself is covered under #latest_version.
      let(:version) { "17.04" }
      let(:ignored_versions) { [">= 0"] }

      it { is_expected.to be_falsey }
    end
  end

  describe "#updated_requirements" do
    subject { checker.updated_requirements }

    context "when specified with a tag in helm chart" do
      it "updates the requirement" do
        expect(checker.updated_requirements).to eq(
          [{
            groups: [],
            file: "Chart.yaml",
            metadata: { type: :helm_chart },
            requirement: "20.11.3",
            source: { tag: "17.11.3" }
          }]
        )
      end

      context "when specified with a tag in values" do
        let(:file_name) { "values.yaml" }

        it "updates the requirement" do
          expect(checker.updated_requirements).to eq(
            [{
              groups: [],
              file: "values.yaml",
              metadata: { type: :helm_chart },
              requirement: "20.11.3",
              source: { tag: "17.11.3" }
            }]
          )
        end
      end
    end

    context "with a docker-image dependency" do
      let(:dependency_type) { { type: :docker_image } }

      before { allow(checker).to receive(:latest_version).and_return(Dependabot::Helm::Version.new("20.11.3")) }

      it "overwrites the requirement with the exact latest version" do
        expect(checker.updated_requirements.first[:requirement]).to eq("20.11.3")
      end
    end

    context "when a requirement has no metadata type" do
      let(:dependency_type) { {} }

      before { allow(checker).to receive(:latest_version).and_return(Dependabot::Helm::Version.new("20.11.3")) }

      it "leaves the requirement unchanged" do
        expect(checker.updated_requirements.first[:requirement]).to be_nil
      end
    end
  end

  describe "versioning-strategy (range-preserving updates)" do
    # The Chart.yaml constraint lives in dependency.version for helm chart deps.
    let(:version) { "^1.0.0" }

    before { allow(checker).to receive(:latest_version).and_return(latest) }

    context "when the latest OCI tag has a v prefix" do
      let(:version) { "v1.8.1" }
      let(:latest) { Dependabot::Helm::ImageTag.new("v1.9.0") }

      it "does not duplicate the prefix" do
        expect(checker.updated_requirements.first[:requirement]).to eq("v1.9.0")
      end

      context "with a caret prerelease requirement" do
        let(:version) { "^v1.9.0-beta.1" }
        let(:latest) { Dependabot::Helm::ImageTag.new("v1.9.0-beta.2") }

        it "preserves the operator and a single v prefix" do
          expect(checker.updated_requirements.first[:requirement]).to eq("^v1.9.0-beta.2")
        end
      end
    end

    context "with increase-if-necessary" do
      let(:requirements_update_strategy) do
        Dependabot::RequirementsUpdateStrategy::BumpVersionsIfNecessary
      end

      context "when the latest version is already in range" do
        let(:latest) { Dependabot::Helm::Version.new("1.0.5") }

        it "does not report an update" do
          expect(checker.can_update?(requirements_to_unlock: :own)).to be(false)
        end
      end

      context "when the latest version is out of range" do
        let(:latest) { Dependabot::Helm::Version.new("2.0.0") }

        it "reports an update" do
          expect(checker.can_update?(requirements_to_unlock: :own)).to be(true)
        end

        it "bumps the constraint to ^2.0.0" do
          expect(checker.updated_requirements.first[:requirement]).to eq("^2.0.0")
        end
      end
    end

    context "with widen" do
      let(:requirements_update_strategy) { Dependabot::RequirementsUpdateStrategy::WidenRanges }

      context "when in range" do
        let(:latest) { Dependabot::Helm::Version.new("1.0.5") }

        it "does not report an update" do
          expect(checker.can_update?(requirements_to_unlock: :own)).to be(false)
        end
      end
    end

    context "with the default strategy (increase)" do
      let(:latest) { Dependabot::Helm::Version.new("1.0.5") }

      it "bumps the caret floor" do
        expect(checker.updated_requirements.first[:requirement]).to eq("^1.0.5")
      end

      it "reports an update even though it is in range" do
        expect(checker.can_update?(requirements_to_unlock: :own)).to be(true)
      end
    end

    context "with an explicit comparator-range constraint" do
      # dependency.version holds the Chart.yaml constraint; a multi-comparator
      # range can't parse as a single version, so the checker anchors on its
      # lowest version instead of crashing.
      let(:version) { ">=1.0.0 <2.0.0" }
      let(:requirements_update_strategy) { Dependabot::RequirementsUpdateStrategy::WidenRanges }
      let(:latest) { Dependabot::Helm::Version.new("2.5.0") }

      it "does not raise and widens the range" do
        expect { checker.can_update?(requirements_to_unlock: :own) }.not_to raise_error
        expect(checker.updated_requirements.first[:requirement]).to eq(">=1.0.0 <3.0.0")
      end
    end

    context "with v-prefixed upper bounds" do
      let(:latest) { Dependabot::Helm::ImageTag.new("v2.5.0") }

      context "when used in a comparator range" do
        let(:version) { ">=v1.0.0 <v2.0.0" }

        it "widens the upper bound and preserves its prefix" do
          expect(checker.updated_requirements.first[:requirement]).to eq(">=v1.0.0 <v3.0.0")
        end
      end

      context "when used in a hyphen range" do
        let(:version) { "v1.0.0 - v2.0.0" }

        it "widens the upper bound and preserves its prefix" do
          expect(checker.updated_requirements.first[:requirement]).to eq("v1.0.0 - v3.0.0")
        end
      end
    end

    context "with the default strategy (increase) and an in-range comparator range" do
      # Regression: the updater leaves a comparator range untouched when the
      # latest version already satisfies it, so can_update? must not report an
      # update (otherwise the file updater raises "Expected content to change!").
      let(:version) { ">=1.0.0 <2.0.0" }
      let(:latest) { Dependabot::Helm::Version.new("1.5.0") }

      it "does not report an update" do
        expect(checker.can_update?(requirements_to_unlock: :own)).to be(false)
      end

      it "leaves the requirement unchanged" do
        expect(checker.updated_requirements.first[:requirement]).to eq(">=1.0.0 <2.0.0")
      end
    end

    context "with the default strategy (increase) and an out-of-range comparator range" do
      let(:version) { ">=1.0.0 <2.0.0" }
      let(:latest) { Dependabot::Helm::Version.new("2.5.0") }

      it "reports an update and widens the upper bound" do
        expect(checker.can_update?(requirements_to_unlock: :own)).to be(true)
        expect(checker.updated_requirements.first[:requirement]).to eq(">=1.0.0 <3.0.0")
      end
    end

    context "with widen and an OR range where every alternative is out of range" do
      # Regression: widen must actually widen (append an alternative). Reporting
      # can_update? while leaving the constraint unchanged would crash the file
      # updater with "Expected content to change!".
      let(:version) { "^0.5.0 || ^1.0.0" }
      let(:requirements_update_strategy) { Dependabot::RequirementsUpdateStrategy::WidenRanges }
      let(:latest) { Dependabot::Helm::Version.new("3.0.0") }

      it "reports an update and appends a new alternative" do
        expect(checker.can_update?(requirements_to_unlock: :own)).to be(true)
        expect(checker.updated_requirements.first[:requirement]).to eq("^0.5.0 || ^1.0.0 || ^3.0.0")
      end
    end

    context "with widen and an OR range already satisfied" do
      let(:version) { "^1.0.0 || ^2.0.0" }
      let(:requirements_update_strategy) { Dependabot::RequirementsUpdateStrategy::WidenRanges }
      let(:latest) { Dependabot::Helm::Version.new("1.5.0") }

      it "does not report an update" do
        expect(checker.can_update?(requirements_to_unlock: :own)).to be(false)
      end
    end

    context "when the dependency carries several requirements (same chart, different constraints)" do
      # DependencySet merges same-named occurrences into one dependency with
      # multiple requirements; each must be updated by its own source[:tag],
      # not the single combined dependency.version.
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "common",
          version: "^1.0.0",
          requirements: [
            { requirement: nil, groups: [], file: "Chart.yaml",
              source: { tag: "^1.0.0" }, metadata: { type: :helm_chart } },
            { requirement: nil, groups: [], file: "Chart.yaml",
              source: { tag: "1.2.0" }, metadata: { type: :helm_chart } }
          ],
          package_manager: "helm"
        )
      end
      let(:latest) { Dependabot::Helm::Version.new("1.5.0") }

      it "updates each requirement by its own authored constraint" do
        expect(checker.can_update?(requirements_to_unlock: :own)).to be(true)
        updated = checker.updated_requirements.map { |r| [r.dig(:source, :tag), r[:requirement]] }
        expect(updated).to contain_exactly(["^1.0.0", "^1.5.0"], ["1.2.0", "1.5.0"])
      end

      context "when a lower occurrence needs an update the highest one does not" do
        # Regression: the anchor is the lowest occurrence (1.0.0), not the
        # combined dependency.version (^5.0.0). Otherwise latest 5.0.0 would gate
        # out as "not newer" and the ^1.0.0 occurrence would never be widened.
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "common",
            version: "^5.0.0",
            requirements: [
              { requirement: nil, groups: [], file: "Chart.yaml",
                source: { tag: "^5.0.0" }, metadata: { type: :helm_chart } },
              { requirement: nil, groups: [], file: "sub/Chart.yaml",
                source: { tag: "^1.0.0" }, metadata: { type: :helm_chart } }
            ],
            package_manager: "helm"
          )
        end
        let(:latest) { Dependabot::Helm::Version.new("5.0.0") }

        it "still reports the update" do
          expect(checker.can_update?(requirements_to_unlock: :own)).to be(true)
        end
      end
    end

    context "with an upper-only range whose latest equals the ceiling" do
      # Regression: "<2.0.0" must anchor at 0, not at its ceiling. A latest of
      # exactly 2.0.0 is outside the range, so widen should report and widen it.
      let(:version) { "<2.0.0" }
      let(:requirements_update_strategy) { Dependabot::RequirementsUpdateStrategy::WidenRanges }
      let(:latest) { Dependabot::Helm::Version.new("2.0.0") }

      it "reports an update and widens the upper bound" do
        expect(checker.can_update?(requirements_to_unlock: :own)).to be(true)
        expect(checker.updated_requirements.first[:requirement]).to eq("<3.0.0")
      end
    end

    context "with a != exclusion combined with an upper bound" do
      # Regression: the anchor must not treat the excluded operand (9.0.0) as a
      # lower bound, or a new 2.0.0 would be filtered out before widening.
      let(:version) { "!=9.0.0 <2.0.0" }
      let(:requirements_update_strategy) { Dependabot::RequirementsUpdateStrategy::WidenRanges }
      let(:latest) { Dependabot::Helm::Version.new("2.0.0") }

      it "anchors below the exclusion and reports an update" do
        expect(checker.can_update?(requirements_to_unlock: :own)).to be(true)
      end
    end
  end

  describe "#filter_valid_releases" do
    let(:releases) do
      [
        { "version" => "17.0.0" },
        { "version" => "17.7.1" }, # This version caused the original Sorbet error
        { "version" => "18.0.0" },
        { "version" => "19.0.0" },
        { "version" => "20.0.0" }
      ]
    end

    context "when the constraint is a range" do
      let(:releases) { [{ "version" => "0.5.0" }, { "version" => "1.5.0" }, { "version" => "2.5.0" }] }

      context "with a comma-AND lower bound not written first" do
        # Regression: the anchor must read the >= lower bound (1.0.0), not be
        # thrown off by the leading < operand, so 0.5.0 is filtered out.
        let(:version) { "<2.0.0,>=1.0.0" }

        it "filters versions below the range's lower bound" do
          result = checker.send(:filter_valid_releases, releases)
          expect(result.map { |r| r["version"] }).to contain_exactly("1.5.0", "2.5.0")
        end
      end

      context "with an OR branch that has no lower bound" do
        # Regression: an unbounded-below branch means the constraint permits
        # arbitrarily low versions, so the anchor is 0 and nothing is filtered.
        let(:version) { "<=2.0.0 || >=10.0.0" }

        it "keeps all versions" do
          result = checker.send(:filter_valid_releases, releases)
          expect(result.map { |r| r["version"] }).to contain_exactly("0.5.0", "1.5.0", "2.5.0")
        end
      end

      context "with an OR of exact pins" do
        # Regression: an exact branch has a real floor (its version), even though
        # min_version reports nil for "=", so the anchor is the lowest pin (1.0.0)
        # and 0.5.0 is filtered out.
        let(:version) { "1.0.0 || 2.0.0" }

        it "anchors on the lowest pinned version" do
          result = checker.send(:filter_valid_releases, releases)
          expect(result.map { |r| r["version"] }).to contain_exactly("1.5.0", "2.5.0")
        end
      end
    end
  end

  describe "#fetch_helm_chart_index" do
    subject(:latest_chart_version) { checker.send(:fetch_latest_chart_version) }

    let(:credentials) { [] }
    let(:index_content) { fixture("helm", "registry", "bitnami.yaml") }
    let(:source) { { registry: repo_url, tag: version } }

    before do
      allow(Dependabot::Helm::Helpers).to receive_messages(add_repo: "", update_repo: "")
      allow(Dependabot::Helm::Helpers).to receive(:search_releases)
        .with(anything)
        .and_return("")

      stub_request(:get, "#{repo_url}/index.yaml")
        .to_return(
          status: 200,
          body: index_content
        )
    end

    context "when helm CLI search fails" do
      it "falls back to fetching from index.yaml" do
        expect(Dependabot::Helm::Helpers).to receive(:search_releases)
        expect(checker).to receive(:fetch_releases_from_index).and_call_original
        expect(checker).to receive(:fetch_helm_chart_index).with("#{repo_url}/index.yaml").and_call_original

        latest_chart_version
      end

      it "returns the latest version from the index" do
        expect(latest_chart_version).to eq(Dependabot::Helm::Version.new("20.11.3"))
      end

      context "when chart releases have creation dates and cooldown is enabled" do
        let(:repo_url) { "https://charts.example.com" }
        let(:version) { "1.0.0" }
        let(:dependency_name) { "example-chart" }
        let(:source) { { registry: repo_url, tag: version } }
        let(:timestamp_quotes) { "" }
        let(:old_created) { (Time.now.utc - (10 * 24 * 60 * 60)).iso8601 }
        let(:fresh_created) { (Time.now.utc - (24 * 60 * 60)).iso8601 }
        let(:index_content) do
          <<~YAML
            entries:
              example-chart:
                - version: 1.0.0
                  created: #{timestamp_quotes}#{old_created}#{timestamp_quotes}
                - version: 1.1.0
                  created: #{timestamp_quotes}#{old_created}#{timestamp_quotes}
                - version: 1.2.0
                  created: #{timestamp_quotes}#{fresh_created}#{timestamp_quotes}
          YAML
        end
        let(:checker) do
          described_class.new(
            dependency: dependency,
            dependency_files: [],
            credentials: [],
            update_cooldown: Dependabot::Package::ReleaseCooldownOptions.new(default_days: 5)
          )
        end

        it "uses the latest version outside the five-day cooldown" do
          expect(checker.latest_version).to eq(Dependabot::Helm::Version.new("1.1.0"))
        end

        context "when the timestamps are quoted" do
          let(:timestamp_quotes) { '"' }

          it "uses the latest version outside the five-day cooldown" do
            expect(checker.latest_version).to eq(Dependabot::Helm::Version.new("1.1.0"))
          end
        end
      end

      context "when an undated entry precedes a dated entry in cooldown" do
        let(:repo_url) { "https://charts.example.com" }
        let(:version) { "1.0.0" }
        let(:dependency_name) { "example-chart" }
        let(:source) { { registry: repo_url, tag: version } }
        let(:index_content) do
          <<~YAML
            entries:
              example-chart:
                - version: 1.0.0
                - version: 1.1.0
                - version: 1.2.0
                  created: #{Time.now.utc.iso8601}
          YAML
        end
        let(:checker) do
          described_class.new(
            dependency: dependency,
            dependency_files: [],
            credentials: [],
            update_cooldown: Dependabot::Package::ReleaseCooldownOptions.new(default_days: 5)
          )
        end

        it "filters dated releases while allowing undated versions" do
          expect(checker.latest_version).to eq(Dependabot::Helm::Version.new("1.1.0"))
        end
      end

      context "when the index only has an older prerelease than the current version" do
        let(:version) { "1.9.0-beta10" }
        let(:index_content) do
          { "entries" => { "redis" => [{ "version" => "1.9.0-beta2" }] } }.to_yaml
        end

        it "does not treat the older prerelease as a stable update" do
          expect(latest_chart_version).to be_nil
          expect(checker.can_update?(requirements_to_unlock: :own)).to be(false)
        end
      end

      context "when the index only publishes pre-releases above the current version" do
        let(:index_content) do
          <<~YAML
            apiVersion: v1
            entries:
              redis:
              - version: "17.11.3"
              - version: "20.11.4-beta.0"
              - version: "20.11.4-beta.1"
              - version: "20.11.4-123abc"
          YAML
        end

        # Helm::Version can't parse "20.11.4-123abc" at all, so this also checks
        # that pre-releases are dropped before parsing.
        it "does not propose the unpublished release" do
          expect(checker.latest_version).to be_nil
        end
      end

      context "when the index has betas of the next major next to a newer release" do
        let(:index_content) do
          <<~YAML
            apiVersion: v1
            entries:
              redis:
              - version: "17.11.3"
              - version: "17.11.4"
              - version: "18.0.0-beta.1"
              - version: "18.0.0-beta.2"
          YAML
        end

        it "returns the release" do
          expect(checker.latest_version).to eq(Dependabot::Helm::Version.new("17.11.4"))
        end
      end

      context "when the request returns a string" do
        before do
          stub_request(:get, "#{repo_url}/index.yaml")
            .to_return(
              status: 200,
              body: "Not found"
            )
        end

        it "returns nil" do
          expect(latest_chart_version).to be_nil
        end

        it "logs an error" do
          expect(Dependabot.logger).to receive(:error).with(/Error parsing Helm index/)
          latest_chart_version
        end
      end
    end

    context "with an oci protocol" do
      before do
        allow(checker).to receive(:fetch_latest_oci_tag)
          .with(dependency_name, repo_url)
          .and_return(
            Dependabot::Helm::UpdateChecker::OciTagScanResult.new(version: nil)
          )
      end

      let(:repo_url) { "oci://charts.bitnami.com/bitnami" }

      it "does not fall back to an unverified index version" do
        expect(Excon).not_to receive(:get)
        expect(latest_chart_version).to be_nil
      end
    end

    describe "#fetch_tags_with_release_date_using_oci" do
      let(:tags) { ["1.0.0", "1.1.0", "2.0.0+build.123", "latest"] }
      let(:oci_response) do
        {
          "annotations" => {
            "org.opencontainers.image.created" => "2024-01-15T10:00:00Z"
          }
        }.to_json
      end

      before do
        allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
          .and_return(oci_response)
      end

      context "when OCI response is empty" do
        let(:tags) { ["1.0.0", "1.1.0"] }

        before do
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with(repo_url, "1.0.0").and_return("")
          allow(Dependabot::Helm::Helpers).to receive(:fetch_tags_with_release_date_using_oci)
            .with(repo_url, "1.1.0").and_return({ "annotations" => {} }.to_json)
        end

        it "skips tags with empty responses" do
          result = checker.send(:fetch_tags_with_release_date_using_oci, tags, repo_url)

          expect(result.length).to eq(1)
          expect(result.first.tag).to eq("1.1.0")
        end
      end

      it "fetches release dates for each tag" do
        result = checker.send(:fetch_tags_with_release_date_using_oci, tags, repo_url)

        expect(result).to be_an(Array)
        expect(result.length).to eq(4)
        # expect(result).to all(be_a(Dependabot::Helm::GitTagWithDetail))
      end

      it "extracts release date from OCI annotations" do
        result = checker.send(:fetch_tags_with_release_date_using_oci, tags, repo_url)

        expect(result.first.release_date).to eq("2024-01-15T10:00:00Z")
      end
    end
  end
end
