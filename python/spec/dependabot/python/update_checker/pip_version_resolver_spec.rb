# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/python/requirement"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/python/update_checker/pip_version_resolver"
require_relative "shared_examples_for_pip_pyproject_reads"

RSpec.describe Dependabot::Python::UpdateChecker::PipVersionResolver do
  before do
    stub_request(:get, pypi_url).to_return(status: 200, body: pypi_response)
  end

  let(:pypi_url) { "https://pypi.org/simple/luigi/" }
  let(:pypi_response) { fixture("pypi", "pypi_simple_response.html") }
  let(:resolver) do
    described_class.new(
      dependency: dependency,
      dependency_files: dependency_files,
      credentials: credentials,
      ignored_versions: ignored_versions,
      security_advisories: security_advisories
    )
  end
  let(:credentials) do
    [Dependabot::Credential.new(
      {
        "type" => "git_source",
        "host" => "github.com",
        "username" => "x-access-token",
        "password" => "token"
      }
    )]
  end
  let(:ignored_versions) { [] }
  let(:security_advisories) { [] }
  let(:dependency_files) { [requirements_file, python_version_file] }
  let(:requirements_file) do
    Dependabot::DependencyFile.new(
      name: "requirements.txt",
      content: fixture("requirements", requirements_fixture_name)
    )
  end
  let(:requirements_fixture_name) { "version_specified.txt" }
  let(:python_version_file) do
    Dependabot::DependencyFile.new(
      name: ".python-version",
      content: python_version_content
    )
  end
  let(:python_version_content) { "3.11.0\n" }
  let(:pypi_response) { fixture("pypi", "pypi_simple_response_django.html") }
  let(:pypi_url) { "https://pypi.org/simple/django/" }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: dependency_version,
      requirements: dependency_requirements,
      package_manager: "pip"
    )
  end
  let(:dependency_name) { "django" }
  let(:dependency_version) { "1.2.4" }
  let(:dependency_requirements) do
    [{
      file: "requirements.txt",
      requirement: "==1.2.4",
      groups: [],
      source: nil
    }]
  end

  describe ".fetch_metadata" do
    it "fast-fails repeated optional requests without suppressing other packages" do
      error = Excon::Error::Timeout.new("unreachable")
      response = Excon::Response.new(status: 200, body: "{}")
      requests = []
      allow(Excon).to receive(:get) do |url, **_kwargs|
        requests << url
        raise error if url.include?("package-a")

        response
      end

      expect do
        described_class.fetch_metadata(
          credentials: credentials,
          url: "https://metadata.example/package-a/1.0/json/",
          optional: true
        )
      end.to raise_error(Excon::Error::Timeout)

      expect do
        described_class.fetch_metadata(
          credentials: credentials,
          url: "https://metadata.example/package-a/1.0/json/",
          optional: true
        )
      end.to raise_error(Excon::Error::Timeout)

      expect(
        described_class.fetch_metadata(
          credentials: credentials,
          url: "https://metadata.example/package-b/1.0/json/",
          optional: true
        )
      ).to eq(response)
      expect(requests).to contain_exactly(
        "https://metadata.example/package-a/1.0/json/",
        "https://metadata.example/package-b/1.0/json/"
      )
    end
  end

  describe "#resolvable_versions_with_full_unlock" do
    let(:dependency_files) do
      [
        Dependabot::DependencyFile.new(name: "constraints.txt", content: "sdk==1.0.0\n"),
        Dependabot::DependencyFile.new(
          name: "requirements.txt", content: "-c constraints.txt\ncore==1.0.0\nfixed==1.0.0\n"
        )
      ]
    end
    let(:dependency_group) do
      Dependabot::DependencyGroup.new(name: "python", rules: { "patterns" => ["*"] })
    end
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "sdk",
        version: "1.0.0",
        requirements: [{ file: "constraints.txt", requirement: "==1.0.0", groups: [], source: nil }],
        package_manager: "pip"
      )
    end
    let(:peer_requirements) { [{ file: "requirements.txt", requirement: "==1.0.0", groups: [], source: nil }] }
    let(:peer) do
      Dependabot::Dependency.new(
        name: "core",
        version: "1.0.0",
        requirements: peer_requirements,
        package_manager: "pip"
      )
    end
    let(:security_advisories) do
      [
        Dependabot::SecurityAdvisory.new(
          dependency_name: "sdk",
          package_manager: "pip",
          vulnerable_versions: [Dependabot::Python::Requirement.new("< 2.0.0")]
        )
      ]
    end
    let(:resolver) do
      described_class.new(
        dependency: dependency,
        dependency_files: dependency_files,
        credentials: credentials,
        ignored_versions: [],
        security_advisories: security_advisories,
        dependency_group: dependency_group,
        grouped_dependencies: [dependency, peer]
      )
    end
    let(:sdk_candidate) { Dependabot::Python::Version.new("2.0.0") }
    let(:core_candidate) { Dependabot::Python::Version.new("1.5.0") }
    let(:sdk_candidates) { [sdk_candidate] }
    let(:core_candidates) { [core_candidate] }
    let(:sdk_requirements) { { sdk_candidate => ["core>=1.5"] } }
    let(:core_requirements) { { core_candidate => ["sdk>=2", "fixed==1"] } }
    let(:peer_resolver) do
      described_class.new(
        dependency: peer,
        dependency_files: dependency_files,
        credentials: credentials,
        ignored_versions: [],
        security_advisories: [],
        dependency_group: dependency_group,
        grouped_dependencies: [peer]
      )
    end

    before do
      %w(sdk core fixed).each do |name|
        stub_request(:get, "https://pypi.org/pypi/#{name}/1.0.0/json/")
          .to_return(status: 200, body: { info: { requires_dist: [] } }.to_json)
      end
      { "sdk" => sdk_requirements, "core" => core_requirements }.each do |name, requirements|
        requirements.each do |version, entries|
          stub_request(:get, "https://pypi.org/pypi/#{name}/#{version}/json/")
            .to_return(status: 200, body: { info: { requires_dist: entries } }.to_json)
        end
      end
      { resolver => sdk_candidates, peer_resolver => core_candidates }.each do |candidate_resolver, versions|
        allow(candidate_resolver).to receive(:latest_version_finder)
          .and_return(double(eligible_releases: versions.map { |version| double(version: version) }))
      end
      allow(resolver).to receive(:resolver_for_group_peer).with(peer).and_return(peer_resolver)
    end

    it "does not apply the lead dependency's advisories to its peer candidate" do
      expect(resolver.resolvable_versions_with_full_unlock).to eq("sdk" => sdk_candidate, "core" => core_candidate)
    end

    context "when the newest peer release conflicts with an out-of-group pin in the consuming file" do
      let(:incompatible_core) { Dependabot::Python::Version.new("3.0.0") }
      let(:core_candidates) { [incompatible_core, core_candidate] }
      let(:core_requirements) { super().merge(incompatible_core => ["fixed>=2"]) }

      it "selects a lower peer release compatible with the lead's pin scope" do
        expect(resolver.resolvable_versions_with_full_unlock).to eq("sdk" => sdk_candidate, "core" => core_candidate)
      end
    end

    context "when only a later safe lead release has a compatible peer release" do
      let(:later_sdk) { Dependabot::Python::Version.new("3.0.0") }
      let(:sdk_candidates) { [sdk_candidate, later_sdk] }
      let(:sdk_requirements) { super().merge(later_sdk => ["core>=1.5"]) }
      let(:core_requirements) { { core_candidate => ["sdk>=3"] } }

      it "tries the later safe release after the minimum fix fails" do
        expect(resolver.resolvable_versions_with_full_unlock).to eq("sdk" => later_sdk, "core" => core_candidate)
        expect(resolver).to have_received(:resolver_for_group_peer).with(peer).once
      end
    end

    context "when the peer comes only from a compiled output" do
      let(:peer_requirements) { [] }

      it "rejects the update instead of returning a peer with no editable requirements" do
        expect(resolver.resolvable_versions_with_full_unlock).to be_nil
      end
    end

    context "when the constraints pin feeds a pip-compile consumer" do
      let(:dependency_files) { [constraints_file, requirements_in, compiled_requirements] }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "sdk",
          version: "1.0.0",
          requirements: [{
            file: "requirements/constraints.txt", requirement: "==1.0.0", groups: [], source: nil
          }],
          package_manager: "pip"
        )
      end
      let(:constraints_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/constraints.txt",
          content: "sdk==1.0.0\n"
        )
      end
      let(:requirements_in) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.in",
          content: "-r constraints.txt\n"
        )
      end
      let(:compiled_requirements) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.txt",
          content: "sdk==1.0.0\n"
        )
      end

      it "rejects a full unlock that would leave the compiled consumer unchanged" do
        expect(resolver.resolvable_versions_with_full_unlock).to be_nil
      end

      context "when the dependency is not in the compiled consumer" do
        let(:compiled_requirements) do
          Dependabot::DependencyFile.new(
            name: "requirements/test.txt",
            content: "another-package==1.0.0\n"
          )
        end

        it "allows the full unlock" do
          expect(resolver.resolvable_versions_with_full_unlock).to eq("sdk" => sdk_candidate)
        end
      end
    end
  end

  it_behaves_like "a pip resolver reading pyproject constraints"

  describe "#latest_resolvable_version" do
    subject(:latest_resolvable_version) { resolver.latest_resolvable_version }

    context "when a constraints pin is consumed by pip-compile" do
      let(:dependency_files) { [constraints_file, requirements_in, compiled_requirements] }
      let(:dependency_requirements) do
        [{ file: "requirements/constraints.txt", requirement: "==1.2.4", groups: [], source: nil }]
      end
      let(:constraints_file) do
        Dependabot::DependencyFile.new(
          name: "requirements/constraints.txt",
          content: "django==1.2.4\n"
        )
      end
      let(:requirements_in) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.in",
          content: "-c constraints.txt\n"
        )
      end
      let(:compiled_requirements) do
        Dependabot::DependencyFile.new(
          name: "requirements/test.txt",
          content: "django==1.2.4\n"
        )
      end

      it "rejects an update that would leave the compiled consumer unchanged" do
        expect(latest_resolvable_version).to be_nil
      end

      context "when the compiled input reaches the pin through requirements and constraints includes" do
        let(:dependency_files) { super() + [base_manifest, intermediate_constraints] }
        let(:requirements_in) do
          Dependabot::DependencyFile.new(name: "requirements/test.in", content: "-r ./base.in\n")
        end
        let(:base_manifest) do
          Dependabot::DependencyFile.new(name: "requirements/base.in", content: "-c nested/pins.txt\n")
        end
        let(:intermediate_constraints) do
          Dependabot::DependencyFile.new(name: "requirements/nested/pins.txt", content: "-c ../constraints.txt\n")
        end

        it "rejects the update even though the input does not directly declare the constraint" do
          expect(latest_resolvable_version).to be_nil
        end
      end

      context "when the compiled output has a custom name and multiple possible inputs" do
        let(:dependency_files) { [constraints_file, base_manifest, requirements_in, compiled_requirements] }
        let(:base_manifest) do
          Dependabot::DependencyFile.new(name: "requirements/base.in", content: "requests==2.32.5\n")
        end
        let(:compiled_requirements) do
          Dependabot::DependencyFile.new(
            name: "requirements/prod-lock.txt",
            content: <<~TXT
              # This file is autogenerated by pip-compile
              #    pip-compile --output-file=requirements/prod-lock.txt requirements/test.in
              django==1.2.4
            TXT
          )
        end

        it "checks the input named in the compilation header" do
          expect(latest_resolvable_version).to be_nil
        end
      end

      context "when the dependency is not in the compiled consumer" do
        let(:compiled_requirements) do
          Dependabot::DependencyFile.new(
            name: "requirements/test.txt",
            content: "another-package==1.0.0\n"
          )
        end

        it { is_expected.to eq(Gem::Version.new("3.2.4")) }
      end
    end

    context "with no indication of the Python version" do
      let(:dependency_files) { [requirements_file] }

      it { is_expected.to eq(Gem::Version.new("3.2.4")) }
    end

    context "with a .python-version file" do
      let(:dependency_files) { [requirements_file, python_version_file] }
      let(:python_version_content) { "3.11.0\n" }

      it { is_expected.to eq(Gem::Version.new("3.2.4")) }

      context "when the version is set to the oldest version of python supported by Dependabot" do
        let(:python_version_content) { "3.10.0\n" }

        it { is_expected.to eq(Gem::Version.new("3.2.4")) }
      end

      context "when the version is set to a python version no longer supported by Dependabot" do
        let(:python_version_content) { "3.9.0\n" }

        it "raises a helpful error" do
          expect { latest_resolvable_version }.to raise_error(Dependabot::ToolVersionNotSupported) do |err|
            expect(err.message).to start_with(
              "Dependabot detected the following Python requirement for your project: '3.9.0'."
            )
          end
        end
      end

      it "caches candidate transport failures separately from optional peer failures" do
        error = Excon::Error::Timeout.new("unreachable")
        response = Excon::Response.new(status: 200, body: "{}")
        request_count = 0
        allow(Excon).to receive(:get) do
          request_count += 1
          raise error if request_count == 1

          response
        end

        expect do
          described_class.fetch_metadata(
            credentials: credentials,
            url: "https://metadata.example/package-a/1.0/json/",
            optional: false,
            bypass_registry_error_cache: true
          )
        end.to raise_error(Excon::Error::Timeout)

        expect do
          described_class.fetch_metadata(
            credentials: credentials,
            url: "https://metadata.example/package-b/1.0/json/",
            optional: false,
            bypass_registry_error_cache: true
          )
        end.to raise_error(Excon::Error::Timeout)

        expect(
          described_class.fetch_metadata(
            credentials: credentials,
            url: "https://metadata.example/package-b/1.0/json/",
            optional: true
          )
        ).to eq(response)
        expect(request_count).to eq(2)
      end
    end
  end

  describe "with another exact pin in the same constraints file" do
    subject(:latest_resolvable_version) { resolver.latest_resolvable_version }

    let(:dependency_files) { [pyproject_file, constraints_file, python_version_file] }
    let(:pyproject_file) do
      Dependabot::DependencyFile.new(
        name: "pyproject.toml",
        content: "[project]\nname = \"example\"\nversion = \"0.1.0\"\ndependencies = [\"requests\"]\n"
      )
    end
    let(:constraints_file) do
      Dependabot::DependencyFile.new(
        name: "constraints.txt",
        content: constraints_content
      )
    end
    let(:constraints_content) do
      "requests==2.31.0 \\\n    --hash=sha256:abc\n    # via example\ndjango==1.2.4\n    # via requests\n"
    end
    let(:dependency_requirements) do
      [{ file: "constraints.txt", requirement: "==1.2.4", groups: [], source: nil }]
    end
    let(:requires_dist) { ["django==1.2.4", "idna<4,>=2.5"] }

    before do
      registry_finder = instance_double(
        Dependabot::Python::Package::PackageRegistryFinder,
        registry_urls: ["https://pypi.org/simple/"]
      )
      allow(Dependabot::Python::Package::PackageRegistryFinder).to receive(:new).and_return(registry_finder)
      stub_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/")
        .to_return(status: 200, body: { info: { requires_dist: requires_dist } }.to_json)
    end

    it "does not propose a version the pinned package does not allow" do
      expect(latest_resolvable_version).to be_nil
    end

    context "when the pinned package metadata uses parenthesized requirements" do
      let(:requires_dist) { ["django (<2)"] }

      it { is_expected.to be_nil }
    end

    context "when the pinned package allows the latest version" do
      let(:requires_dist) { ["django>=1.2"] }

      before do
        stub_request(:get, "https://pypi.org/pypi/django/3.2.4/json/")
          .to_return(status: 200, body: { info: { requires_dist: ["requests<3"] } }.to_json)
      end

      it { is_expected.to eq(Gem::Version.new("3.2.4")) }
    end

    context "when the candidate requires a version that conflicts with a peer pin" do
      let(:requires_dist) { [] }

      before do
        stub_request(:get, "https://pypi.org/pypi/django/3.2.4/json/")
          .to_return(status: 200, body: { info: { requires_dist: ["requests<2"] } }.to_json)
      end

      it "does not allow a grouped candidate that conflicts with the pinned peer" do
        expect(latest_resolvable_version).to be_nil
      end
    end

    context "when candidate metadata lookup fails" do
      let(:requires_dist) { [] }

      before do
        stub_request(:get, "https://pypi.org/pypi/django/3.2.4/json/")
          .to_return(status: 503, body: "")
      end

      it "does not allow an unchecked candidate" do
        expect(latest_resolvable_version).to be_nil
      end
    end

    context "when fetching candidate metadata" do
      let(:requires_dist) { ["django>=1.2"] }

      before do
        stub_request(:get, "https://pypi.org/pypi/django/3.2.4/json/")
          .to_return(status: 200, body: { info: { requires_dist: [] } }.to_json)
      end

      it "does not use RegistryClient's host-wide failure cache" do
        allow(Dependabot::RegistryClient).to receive(:get).and_call_original
        allow(Excon).to receive(:get).and_call_original

        expect(latest_resolvable_version).to eq(Gem::Version.new("3.2.4"))
        expect(Excon).to have_received(:get).with(
          "https://pypi.org/pypi/django/3.2.4/json/",
          hash_including(idempotent: true, retry_interval: 5)
        )
        expect(Dependabot::RegistryClient).not_to have_received(:get)
          .with(url: "https://pypi.org/pypi/django/3.2.4/json/")
      end
    end

    context "when candidate metadata is unsupported" do
      let(:requires_dist) { [] }

      before do
        stub_request(:get, "https://pypi.org/pypi/django/3.2.4/json/")
          .to_return(status: 404, body: "")
      end

      it "allows the candidate when the metadata endpoint is not available" do
        expect(latest_resolvable_version).to eq(Gem::Version.new("3.2.4"))
      end
    end

    context "with a parenthesized peer pin" do
      let(:constraints_content) { "requests (==2.31.0)\ndjango==1.2.4\n" }

      it "checks the pinned version" do
        expect(latest_resolvable_version).to be_nil
      end
    end

    context "with an arbitrary-equality peer pin" do
      let(:constraints_content) { "requests===2.31.0\ndjango==1.2.4\n" }

      it "checks the pinned version" do
        expect(latest_resolvable_version).to be_nil
      end
    end

    context "with a peer pin combined with a range" do
      let(:constraints_content) { "requests==2.31.0,<3\ndjango==1.2.4\n" }

      it "checks the concrete equality version" do
        expect(latest_resolvable_version).to be_nil
      end
    end

    context "with compound equality peer pins" do
      let(:constraints_content) { "requests==2.31,===2.31.0\ndjango==1.2.4\n" }

      it "checks the equality version satisfying both specifiers" do
        expect(latest_resolvable_version).to be_nil
        expect(a_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/")).to have_been_made
      end
    end

    context "with a wildcard peer constraint" do
      let(:constraints_content) { "requests==2.31.*\ndjango==1.2.4\n" }

      it "does not request metadata for the non-concrete version" do
        expect(latest_resolvable_version).to eq(Gem::Version.new("3.2.4"))
        expect(a_request(:get, %r{https://pypi.org/pypi/requests/})).not_to have_been_made
      end
    end

    context "with a version split across lines" do
      let(:constraints_content) do
        <<~'TXT'
          django==1.2.4 \
              # via example \
          requests==\
          2.31.0
        TXT
      end

      it "checks the complete pin even when a comment terminates the continuation" do
        expect(latest_resolvable_version).to be_nil
      end
    end

    context "with an inapplicable marker on a continued line" do
      let(:constraints_content) do
        <<~'TXT'
          requests==2.31.0 \
              ; python_version < "3.11"
          django==1.2.4
        TXT
      end

      it "allows the update because the pin does not apply" do
        expect(latest_resolvable_version).to eq(Gem::Version.new("3.2.4"))
      end
    end

    context "with a quoted comment marker value" do
      let(:constraints_content) do
        "requests==2.31.0; os_name == \"ignored # value\" or python_version >= \"3.11\"\ndjango==1.2.4\n"
      end

      it "keeps the applicable peer pin" do
        expect(latest_resolvable_version).to be_nil
      end
    end

    context "with a quoted option marker value" do
      let(:constraints_content) do
        "requests==2.31.0; os_name == \"ignored --hash=value\" or python_version >= \"3.11\"\ndjango==1.2.4\n"
      end

      it "keeps the applicable peer pin" do
        expect(latest_resolvable_version).to be_nil
      end
    end
  end

  describe "#latest_resolvable_version_with_no_unlock" do
    subject { resolver.latest_resolvable_version_with_no_unlock }

    it { is_expected.to eq(Gem::Version.new("1.2.4")) }
  end

  describe "#lowest_resolvable_security_fix_version" do
    subject(:lowest_resolvable_security_fix_version) { resolver.lowest_resolvable_security_fix_version }

    let(:security_advisories) do
      [
        Dependabot::SecurityAdvisory.new(
          dependency_name: dependency_name,
          package_manager: "pip",
          vulnerable_versions: [Dependabot::Python::Requirement.new("<= 2.1.0")]
        )
      ]
    end

    it { is_expected.to eq(Gem::Version.new("2.1.1")) }

    context "with a .python-version file" do
      let(:dependency_files) { [requirements_file, python_version_file] }
      let(:python_version_content) { "3.11.0\n" }

      it { is_expected.to eq(Gem::Version.new("2.1.1")) }

      context "when the version is set to the oldest version of python supported by Dependabot" do
        let(:python_version_content) { "3.10.0\n" }

        it { is_expected.to eq(Gem::Version.new("2.1.1")) }
      end

      context "when version is set to a python version no longer supported by Dependabot" do
        let(:python_version_content) { "3.9.0\n" }

        it "raises a helpful error" do
          expect { lowest_resolvable_security_fix_version }.to raise_error(Dependabot::ToolVersionNotSupported) do |err|
            expect(err.message).to start_with(
              "Dependabot detected the following Python requirement for your project: '3.9.0'."
            )
          end
        end
      end
    end
  end
end
