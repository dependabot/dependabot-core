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

  it_behaves_like "a pip resolver reading pyproject constraints"

  context "with distinct pyproject constraint sets" do
    let(:dependency_requirements) { [{ file: "a/constraints.txt", requirement: "==1.2.4", groups: [], source: nil }] }
    let(:dependency_files) do
      project = "[tool.pip]\nconstraints = 'constraints.txt'"
      [
        python_version_file,
        Dependabot::DependencyFile.new(name: "a/pyproject.toml", content: project),
        Dependabot::DependencyFile.new(name: "b/pyproject.toml", content: project),
        Dependabot::DependencyFile.new(name: "a/constraints.txt", content: "django==1.2.4\n"),
        Dependabot::DependencyFile.new(name: "b/constraints.txt", content: "requests==2.31.0\n")
      ]
    end

    it "does not fetch or enforce a peer pin from another project" do
      expect(resolver.latest_resolvable_version).to eq(Gem::Version.new("3.2.4"))
    end
  end

  context "with an outgoing requirement on a pyproject-only pin" do
    let(:dependency_requirements) { [{ file: "constraints.txt", requirement: "==1.2.4", groups: [], source: nil }] }
    let(:dependency_files) do
      project = "[project]\ndependencies = ['requests==2.31.0']"
      [
        python_version_file,
        Dependabot::DependencyFile.new(name: "constraints.txt", content: "django==1.2.4\n"),
        Dependabot::DependencyFile.new(name: "pyproject.toml", content: project)
      ]
    end

    before do
      stub_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/")
        .to_return(status: 200, body: { info: { requires_dist: [] } }.to_json)
    end

    it "rejects a release that requires changing the pyproject pin" do
      stub_request(:get, "https://pypi.org/pypi/django/3.2.4/json/")
        .to_return(status: 200, body: { info: { requires_dist: ["requests==2.32.0"] } }.to_json)

      expect(resolver.latest_resolvable_version).to be_nil
    end

    it "does not assume a candidate with missing metadata is compatible" do
      stub_request(:get, "https://pypi.org/pypi/django/3.2.4/json/").to_return(status: 404)

      expect(resolver.latest_resolvable_version).to be_nil
    end
  end

  context "with a Simple-only private index and unrelated constraint pins" do
    let(:index_option) { "--index-url" }
    let(:index_url) { "https://packages.example.com/simple/" }
    let(:requirements_content) { "#{index_option} #{index_url}\n-c constraints.txt\n" }
    let(:dependency_requirements) { [{ file: "constraints.txt", requirement: "==1.2.4", groups: [], source: nil }] }
    let(:dependency_files) do
      [
        python_version_file,
        Dependabot::DependencyFile.new(name: "requirements.txt", content: requirements_content),
        Dependabot::DependencyFile.new(name: "constraints.txt", content: "django==1.2.4\nrequests==2.31.0\n")
      ]
    end
    let(:security_advisories) do
      [
        Dependabot::SecurityAdvisory.new(
          dependency_name: dependency_name,
          package_manager: "pip",
          vulnerable_versions: [Dependabot::Python::Requirement.new("<=1.2.4")]
        )
      ]
    end
    let(:candidate_json_url) { "https://packages.example.com/pypi/django/3.2.4/json/" }

    before do
      stub_request(:get, "#{index_url}django/").to_return(
        status: 200, body: '<a href="Django-3.2.4-py3-none-any.whl">Django-3.2.4-py3-none-any.whl</a>'
      )
      stub_request(:get, "https://packages.example.com/pypi/requests/2.31.0/json/").to_return(status: 404)
      stub_request(:get, candidate_json_url).to_return(status: 404)
    end

    it "preserves version and security updates when the release is only listed by the Simple index" do
      expect(resolver.latest_resolvable_version).to eq(Gem::Version.new("3.2.4"))
      expect(resolver.lowest_resolvable_security_fix_version).to eq(Gem::Version.new("3.2.4"))
    end

    it "still rejects a candidate when release JSON returns a server error" do
      stub_request(:get, candidate_json_url).to_return(status: 503)

      expect(resolver.latest_resolvable_version).to be_nil
    end

    context "when the release is also listed by PyPI" do
      let(:index_option) { "--extra-index-url" }

      before do
        stub_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/").to_return(status: 404)
        stub_request(:get, "https://pypi.org/pypi/django/3.2.4/json/").to_return(status: 404)
      end

      it "does not bypass missing release metadata on PyPI" do
        expect(resolver.latest_resolvable_version).to be_nil
      end
    end
  end

  context "with a dependency pinned in a nested constraints file" do
    let(:dependency_requirements) { [{ file: "constraints.txt", requirement: "==1.2.4", groups: [], source: nil }] }
    let(:dependency_files) do
      [
        python_version_file,
        Dependabot::DependencyFile.new(name: "requirements.txt", content: "-c constraints.txt\n"),
        Dependabot::DependencyFile.new(
          name: "constraints.txt",
          content: "django==1.2.4\n-c nested/constraints-core.txt\n"
        ),
        Dependabot::DependencyFile.new(
          name: "nested/constraints-core.txt",
          content: "pydantic==2.13.5\n-c ../constraints.txt\n"
        )
      ]
    end

    before do
      stub_request(:get, "https://pypi.org/pypi/django/3.2.4/json/")
        .to_return(status: 200, body: { info: { requires_dist: ["pydantic==2.14.0"] } }.to_json)
      stub_request(:get, "https://pypi.org/pypi/pydantic/2.13.5/json/")
        .to_return(status: 200, body: { info: { requires_dist: [] } }.to_json)
    end

    it "rejects a release that requires changing the nested pin" do
      expect(resolver.latest_resolvable_version).to be_nil
    end
  end

  context "with a dependency in a nested constraints file" do
    let(:dependency_name) { "pydantic-core" }
    let(:dependency_version) { "2.46.5" }
    let(:dependency_requirements) do
      [{ file: "a/nested/core-pins.txt", requirement: "==2.46.5", groups: [], source: nil }]
    end
    let(:pypi_url) { "https://pypi.org/simple/pydantic-core/" }
    let(:pypi_response) do
      '<a href="pydantic_core-2.50.5.tar.gz">pydantic_core-2.50.5.tar.gz</a>'
    end
    let(:parent_manifest) { Dependabot::DependencyFile.new(name: "requirements.txt", content: "-c a/parent-pins.txt\n") }
    let(:parent_constraint) { "pydantic==2.13.5\n-c nested/core-pins.txt\n" }
    let(:dependency_files) do
      [
        python_version_file,
        parent_manifest,
        Dependabot::DependencyFile.new(name: "a/parent-pins.txt", content: parent_constraint),
        Dependabot::DependencyFile.new(name: "a/nested/core-pins.txt", content: "pydantic-core==2.46.5\n")
      ]
    end

    before do
      stub_request(:get, "https://pypi.org/pypi/pydantic-core/2.50.5/json/")
        .to_return(status: 200, body: { info: { requires_dist: [] } }.to_json)
      stub_request(:get, "https://pypi.org/pypi/pydantic/2.13.5/json/")
        .to_return(status: 200, body: { info: { requires_dist: ["pydantic-core==2.46.5"] } }.to_json)
    end

    it "checks the parent pin against an update in the nested file" do
      expect(resolver.latest_resolvable_version).to be_nil
    end

    context "when the declaring requirements manifest pins the parent" do
      let(:parent_manifest) do
        Dependabot::DependencyFile.new(
          name: "requirements.txt",
          content: "pydantic==2.13.5\n-c a/nested/core-pins.txt\n"
        )
      end
      let(:parent_constraint) { "" }

      it "rejects a standalone update that conflicts with the manifest pin" do
        expect(resolver.latest_resolvable_version).to be_nil
      end
    end

    context "when a pyproject declares the parent constraint file" do
      let(:parent_manifest) do
        Dependabot::DependencyFile.new(name: "a/pyproject.toml", content: "[tool.pip]\nconstraints = 'parent-pins.txt'")
      end

      it "protects a pin in a nested file without a conventional constraints name" do
        expect(resolver.latest_resolvable_version).to be_nil
      end
    end
  end

  context "with a platform-marked constraint pin" do
    let(:dependency_requirements) { [{ file: "constraints.txt", requirement: "==1.2.4", groups: [], source: nil }] }
    let(:release_requirement) { "pydantic==2.14.0" }
    let(:dependency_files) do
      [
        python_version_file,
        Dependabot::DependencyFile.new(name: "requirements.txt", content: "-c constraints.txt\n"),
        Dependabot::DependencyFile.new(
          name: "constraints.txt",
          content: "django==1.2.4\npydantic==2.13.5; sys_platform == 'linux'\n"
        )
      ]
    end

    before do
      stub_request(:get, "https://pypi.org/pypi/django/3.2.4/json/")
        .to_return(status: 200, body: { info: { requires_dist: [release_requirement] } }.to_json)
      stub_request(:get, "https://pypi.org/pypi/pydantic/2.13.5/json/")
        .to_return(status: 200, body: { info: { requires_dist: [] } }.to_json)
    end

    it "rejects a release that conflicts with the platform pin" do
      expect(resolver.latest_resolvable_version).to be_nil
    end

    context "when the release requirement is platform-marked" do
      let(:release_requirement) { "pydantic==2.14.0; sys_platform == 'linux'" }

      it "rejects an update that would conflict on that platform" do
        expect(resolver.latest_resolvable_version).to be_nil
      end
    end

    context "when the release requirement is limited to an inactive extra" do
      let(:release_requirement) do
        "pydantic==2.14.0; python_version >= '3.10' and (sys_platform == 'linux' and extra == 'cli')"
      end

      it "allows the update without that extra" do
        expect(resolver.latest_resolvable_version).to eq(Gem::Version.new("3.2.4"))
      end
    end
  end

  context "with constraints and nested requirements in the same install" do
    let(:dependency_requirements) { [{ file: "pins.txt", requirement: "==1.2.4", groups: [], source: nil }] }
    let(:parent_requirement) { "pydantic [cli]==2.13.5" }
    let(:pins_content) { "django==1.2.4\n" }
    let(:release_requirement) { "django==1.2.4; python_version >= '3.10' and extra == 'cli'" }
    let(:dependency_files) do
      [
        python_version_file,
        Dependabot::DependencyFile.new(name: "requirements.txt", content: "-r config/base.txt\n-c pins.txt\n"),
        Dependabot::DependencyFile.new(name: "config/base.txt", content: "-r parent.txt\n"),
        Dependabot::DependencyFile.new(name: "config/parent.txt", content: "#{parent_requirement}\n"),
        Dependabot::DependencyFile.new(name: "pins.txt", content: pins_content),
        Dependabot::DependencyFile.new(name: "other/requirements.txt", content: "pydantic[cli]==2.13.5\n")
      ]
    end

    before do
      stub_request(:get, "https://pypi.org/pypi/django/3.2.4/json/")
        .to_return(status: 200, body: { info: { requires_dist: [] } }.to_json)
      stub_request(:get, "https://pypi.org/pypi/pydantic/2.13.5/json/")
        .to_return(status: 200, body: { info: { requires_dist: [release_requirement] } }.to_json)
    end

    it "rejects a child update that conflicts with an extra requested in a nested requirements file" do
      expect(resolver.latest_resolvable_version).to be_nil
    end

    context "without the extra requested in this install" do
      let(:parent_requirement) { "pydantic==2.13.5" }

      it "does not apply an extra requested only by another manifest" do
        expect(resolver.latest_resolvable_version).to eq(Gem::Version.new("3.2.4"))
      end
    end

    context "with a base requirement in the parent release" do
      let(:release_requirement) { "django==1.2.4" }

      it "rejects a child update that conflicts with the nested parent pin" do
        expect(resolver.latest_resolvable_version).to be_nil
      end
    end

    context "when updating the package that requests an extra" do
      let(:dependency_name) { "django[cli]" }
      let(:dependency_requirements) do
        [{ file: "config/parent.txt", requirement: "==1.2.4", groups: [], source: nil }]
      end
      let(:parent_requirement) { "django[cli]==1.2.4" }
      let(:pins_content) { "pydantic==2.13.5\n" }

      before do
        stub_request(:get, "https://pypi.org/pypi/django/3.2.4/json/")
          .to_return(status: 200, body: { info: { requires_dist: ["pydantic==2.14.4; extra == 'cli'"] } }.to_json)
      end

      it "rejects a candidate with an incompatible requirement for the requested extra" do
        expect(resolver.latest_resolvable_version).to be_nil
      end

      it "rejects incompatible versions in a planned update across the two included files" do
        updates = [
          Dependabot::Dependency.new(
            name: dependency_name, version: "3.2.4", requirements: dependency_requirements, package_manager: "pip"
          ),
          Dependabot::Dependency.new(
            name: "pydantic",
            version: "2.13.6",
            package_manager: "pip",
            requirements: [{ file: "pins.txt", requirement: "==2.13.6", groups: [], source: nil }]
          )
        ]
        stub_request(:get, "https://pypi.org/pypi/pydantic/2.13.6/json/")
          .to_return(status: 200, body: { info: { requires_dist: [] } }.to_json)

        expect(resolver.compatible_coupled_updates?(updates, [])).to be(false)
      end
    end
  end

  context "with a pin in both a declared and an undeclared constraints file" do
    let(:dependency_requirements) do
      %w(constraints.txt constraints-dev.txt).map do |file|
        { file: file, requirement: "==1.2.4", groups: [], source: nil }
      end
    end
    let(:dependency_files) do
      [
        python_version_file,
        Dependabot::DependencyFile.new(name: "requirements.txt", content: "-c constraints.txt\n"),
        Dependabot::DependencyFile.new(name: "constraints.txt", content: "django==1.2.4\n"),
        Dependabot::DependencyFile.new(name: "constraints-dev.txt", content: "django==1.2.4\npydantic==2.13.5\n")
      ]
    end

    before do
      stub_request(:get, "https://pypi.org/pypi/django/3.2.4/json/")
        .to_return(status: 200, body: { info: { requires_dist: [] } }.to_json)
      stub_request(:get, "https://pypi.org/pypi/pydantic/2.13.5/json/")
        .to_return(status: 200, body: { info: { requires_dist: ["django==1.2.4"] } }.to_json)
    end

    it "checks the pins in the undeclared file" do
      expect(resolver.latest_resolvable_version).to be_nil
    end

    context "when the undeclared file has no conflicting pin" do
      before do
        stub_request(:get, "https://pypi.org/pypi/pydantic/2.13.5/json/")
          .to_return(status: 200, body: { info: { requires_dist: [] } }.to_json)
      end

      it "allows the update" do
        expect(resolver.latest_resolvable_version).to eq(Gem::Version.new("3.2.4"))
      end
    end

    it "checks a planned update against the pins in the undeclared file" do
      updates = [
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "3.2.4",
          requirements: dependency_requirements.map { |req| req.merge(requirement: "==3.2.4") },
          package_manager: "pip"
        )
      ]

      expect(resolver.compatible_coupled_updates?(updates, [])).to be(false)
    end
  end

  context "with updates in multiple constraint scopes" do
    let(:dependency_name) { "pydantic" }
    let(:dependency_version) { "2.13.5" }
    let(:dependency_requirements) do
      [{ file: "a/constraints.txt", requirement: "==2.13.5", groups: [], source: nil }]
    end
    let(:dependency_files) do
      [
        python_version_file,
        Dependabot::DependencyFile.new(
          name: "a/constraints.txt",
          content: "pydantic==2.13.5\npydantic-core==2.46.5\n"
        ),
        Dependabot::DependencyFile.new(
          name: "b/constraints.txt",
          content: "pydantic==2.13.5\npydantic-core==2.46.5\n"
        )
      ]
    end

    before do
      stub_request(:get, "https://pypi.org/pypi/pydantic/2.14.4/json/")
        .to_return(status: 200, body: { info: { requires_dist: ["pydantic-core==2.50.5"] } }.to_json)
      stub_request(:get, "https://pypi.org/pypi/pydantic/2.13.5/json/")
        .to_return(status: 200, body: { info: { requires_dist: ["pydantic-core==2.46.5"] } }.to_json)
      stub_request(:get, "https://pypi.org/pypi/pydantic-core/2.50.5/json/")
        .to_return(status: 200, body: { info: { requires_dist: [] } }.to_json)
    end

    it "validates the companion against every scope where it will be updated" do
      parent_old = [{ file: "a/constraints.txt", requirement: "==2.13.5", groups: [], source: nil }]
      parent_new = [{ file: "a/constraints.txt", requirement: "==2.14.4", groups: [], source: nil }]
      core_old = %w(a b).map do |scope|
        { file: "#{scope}/constraints.txt", requirement: "==2.46.5", groups: [], source: nil }
      end
      core_new = core_old.map { |requirement| requirement.merge(requirement: "==2.50.5") }
      updates = [
        Dependabot::Dependency.new(
          name: "pydantic",
          version: "2.14.4",
          previous_version: "2.13.5",
          requirements: parent_new,
          previous_requirements: parent_old,
          package_manager: "pip"
        ),
        Dependabot::Dependency.new(
          name: "pydantic-core",
          version: "2.50.5",
          previous_version: "2.46.5",
          requirements: core_new,
          previous_requirements: core_old,
          package_manager: "pip"
        )
      ]

      expect(resolver.compatible_coupled_updates?(updates, [])).to be(false)
    end
  end

  context "with multiple constraint files declared by one pyproject" do
    let(:dependency_name) { "pydantic" }
    let(:dependency_version) { "2.13.5" }
    let(:dependency_requirements) do
      [{ file: "constraints-parent.txt", requirement: "==2.13.5", groups: [], source: nil }]
    end
    let(:dependency_files) do
      [
        python_version_file,
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: "[tool.pip]\nconstraints = ['constraints-parent.txt', 'constraints-core.txt']\n"
        ),
        Dependabot::DependencyFile.new(
          name: "constraints-parent.txt",
          content: "pydantic==2.13.5\nconsumer==1.0\n"
        ),
        Dependabot::DependencyFile.new(name: "constraints-core.txt", content: "pydantic-core==2.46.5\n")
      ]
    end

    before do
      stub_request(:get, "https://pypi.org/pypi/pydantic/2.14.4/json/")
        .to_return(status: 200, body: { info: { requires_dist: ["pydantic-core==2.50.5"] } }.to_json)
      stub_request(:get, "https://pypi.org/pypi/pydantic-core/2.50.5/json/")
        .to_return(status: 200, body: { info: { requires_dist: [] } }.to_json)
      stub_request(:get, "https://pypi.org/pypi/consumer/1.0/json/")
        .to_return(status: 200, body: { info: { requires_dist: ["pydantic-core==2.46.5"] } }.to_json)
    end

    it "checks the full constraint set against the grouped update" do
      parent_old = [{ file: "constraints-parent.txt", requirement: "==2.13.5", groups: [], source: nil }]
      parent_new = [{ file: "constraints-parent.txt", requirement: "==2.14.4", groups: [], source: nil }]
      core_old = [{ file: "constraints-core.txt", requirement: "==2.46.5", groups: [], source: nil }]
      core_new = [{ file: "constraints-core.txt", requirement: "==2.50.5", groups: [], source: nil }]
      updates = [
        Dependabot::Dependency.new(
          name: "pydantic",
          version: "2.14.4",
          previous_version: "2.13.5",
          requirements: parent_new,
          previous_requirements: parent_old,
          package_manager: "pip"
        ),
        Dependabot::Dependency.new(
          name: "pydantic-core",
          version: "2.50.5",
          previous_version: "2.46.5",
          requirements: core_new,
          previous_requirements: core_old,
          package_manager: "pip"
        )
      ]

      expect(resolver.compatible_coupled_updates?(updates, [])).to be(false)
    end
  end

  describe "#latest_resolvable_version" do
    subject(:latest_resolvable_version) { resolver.latest_resolvable_version }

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
