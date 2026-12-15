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
  let(:resolver) { described_class.new(**resolver_options) }
  let(:resolver_options) do
    {
      dependency: dependency,
      dependency_files: dependency_files,
      credentials: credentials,
      ignored_versions: ignored_versions,
      security_advisories: security_advisories
    }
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

  context "with exact pins in a constraints file" do
    subject(:coupled_update) { resolver.coupled_update(parsed_dependencies) }

    let(:parsed_dependencies) do
      Dependabot::Python::FileParser.new(dependency_files: dependency_files, source: nil).parse
    end
    let(:dependency_files) { [constraints_file, python_version_file] }
    let(:constraints_file) do
      Dependabot::DependencyFile.new(
        name: "constraints.txt",
        content: <<~TXT
          idna==3.6
              # via
              #   requests
              #   urllib3
          pydantic==2.13.5
              # via my-project (pyproject.toml)
          pydantic-core==2.46.5
              # via pydantic
          requests==2.31.0
              # via my-project (pyproject.toml)
        TXT
      )
    end
    let(:dependency_requirements) do
      [{ file: "constraints.txt", requirement: "==#{dependency_version}", groups: [], source: nil }]
    end

    def stub_versions(name, versions)
      links = versions.map { |v| "<a href=\"https://files.example.com/#{name}-#{v}.tar.gz\">#{name}-#{v}.tar.gz</a>" }
      stub_request(:get, "https://pypi.org/simple/#{name}/")
        .to_return(status: 200, body: "<html><body>#{links.join}</body></html>")
    end

    def stub_requires_dist(name, version, requires_dist)
      stub_request(:get, "https://pypi.org/pypi/#{name}/#{version}/json/")
        .to_return(status: 200, body: { info: { requires_dist: requires_dist } }.to_json)
    end

    before do
      stub_versions("pydantic-core", %w(2.46.5 2.50.5))
      stub_requires_dist("pydantic", "2.13.5", ["pydantic-core==2.46.5", "typing-extensions>=4.14.1"])
      stub_requires_dist("pydantic", "2.14.4", ["pydantic-core==2.50.5"])
      stub_requires_dist("pydantic-core", "2.46.5", ["typing-extensions>=4.14.1"])
      stub_requires_dist("pydantic-core", "2.49.0", ["typing-extensions>=4.14.1"])
      stub_requires_dist("pydantic-core", "2.50.5", ["typing-extensions>=4.14.1"])
      stub_requires_dist("requests", "2.31.0", ["idna (<4,>=2.5)"])
      stub_requires_dist("idna", "3.6", [])
      stub_requires_dist("idna", "3.7", [])
    end

    context "when a pinned dependent requires the current version" do
      let(:dependency_name) { "pydantic-core" }
      let(:dependency_version) { "2.46.5" }

      before { stub_versions("pydantic-core", %w(2.46.5 2.49.0)) }

      it "does not propose the incompatible update" do
        expect(resolver.latest_resolvable_version).to be_nil
        expect(coupled_update).to be_nil
      end

      it "checks extras activated by another unchanged pin" do
        stub_requires_dist("requests", "2.31.0", ["pydantic[feature]>=2"])
        stub_requires_dist("pydantic", "2.13.5", ["pydantic-core==2.46.5; extra == 'feature'"])

        expect(resolver.latest_resolvable_version).to be_nil
      end

      it "ignores an extra edge whose Python marker does not apply" do
        stub_requires_dist("requests", "2.31.0", ["pydantic[feature]>=2; python_version < '3.0'"])
        stub_requires_dist("pydantic", "2.13.5", ["pydantic-core==2.46.5; extra == 'feature'"])

        expect(resolver.latest_resolvable_version.to_s).to eq("2.49.0")
      end

      context "when the parent pin matches the Python major and minor version" do
        let(:python_version_content) { "3.11.18\n" }
        let(:constraints_file) do
          Dependabot::DependencyFile.new(
            name: "constraints.txt",
            content: "pydantic==2.13.5; python_version == '3.11'\npydantic-core==2.46.5\n"
          )
        end

        it "includes the marked pin when the interpreter version has a patch component" do
          expect(resolver.latest_resolvable_version).to be_nil
        end
      end

      context "when setuptools selects an extra on the pinned parent" do
        let(:dependency_files) do
          super() + [Dependabot::DependencyFile.new(
            name: "setup.cfg",
            content: "[options]\ninstall_requires =\n#{setup_requirements}"
          )]
        end
        let(:setup_requirements) { "    pydantic[feature]\n" }

        before { stub_requires_dist("pydantic", "2.13.5", ["pydantic-core==2.46.5; extra == 'feature'"]) }

        it "honors the pin required by the selected extra" do
          expect(resolver.latest_resolvable_version).to be_nil
        end

        context "with more than one declaration of the parent" do
          let(:setup_requirements) { "    pydantic\n    pydantic[feature]\n" }

          it "honors the extra from the later setup declaration" do
            expect(resolver.latest_resolvable_version).to be_nil
          end
        end

        context "when the declaration has an upper-bound Python marker that applies" do
          let(:setup_requirements) { "    pydantic[feature]; python_version < '3.12'\n" }

          it "honors the extra selected by that declaration" do
            expect(resolver.latest_resolvable_version).to be_nil
          end
        end

        context "when the declaration's Python marker does not apply" do
          let(:setup_requirements) { "    pydantic[feature]; python_version < '3.0'\n" }

          it "ignores the extra from that declaration" do
            expect(resolver.latest_resolvable_version.to_s).to eq("2.49.0")
          end
        end
      end

      context "when a manifest not named requirements selects an extra on the pinned dependent" do
        let(:dependency_files) do
          super() + [Dependabot::DependencyFile.new(name: "base.txt", content: manifest_content)]
        end
        let(:manifest_content) { "pydantic[feature]\n" }

        before do
          stub_requires_dist("pydantic", "2.13.5", ["pydantic-core==2.46.5; extra == 'feature'"])
        end

        it "still protects the pin required by that extra" do
          expect(resolver.latest_resolvable_version).to be_nil
        end

        context "when the extra is on a continuation line" do
          let(:manifest_content) { "pydantic\\\n    [feature]\n" }

          it "honors the extra on the continued declaration" do
            expect(resolver.latest_resolvable_version).to be_nil
          end
        end
      end

      context "when the parent pin has parentheses" do
        let(:constraints_file) do
          file = super().dup
          file.content = file.content.sub("pydantic==2.13.5", "pydantic (==2.13.5)")
          file
        end

        it "still protects the parent's exact requirement" do
          expect(resolver.latest_resolvable_version).to be_nil
        end
      end

      context "when the parent uses arbitrary equality" do
        let(:constraints_file) do
          Dependabot::DependencyFile.new(
            name: "constraints.txt",
            content: "pydantic===2.13.5\npydantic-core==2.46.5\n"
          )
        end

        it "includes the pinned parent in compatibility checking" do
          expect(resolver.latest_resolvable_version).to be_nil
        end
      end

      context "when the parent has a compound exact pin" do
        let(:constraints_file) do
          Dependabot::DependencyFile.new(
            name: "constraints.txt",
            content: "pydantic==2.13.5,>=2.0\npydantic-core==2.46.5\n"
          )
        end

        it "includes the exact equality member in compatibility checking" do
          expect(resolver.latest_resolvable_version).to be_nil
        end
      end

      context "with extras in pyproject optional dependencies" do
        let(:dependency_files) do
          super() + [Dependabot::DependencyFile.new(
            name: "pyproject.toml",
            content: "#{section}\nfeature = ['pydantic[feature]']\n"
          )]
        end
        let(:section) { "[project.optional-dependencies]" }

        before { stub_requires_dist("pydantic", "2.13.5", ["pydantic-core==2.46.5; extra == 'feature'"]) }

        it "honors the pin required by the optional extra" do
          expect(resolver.latest_resolvable_version).to be_nil
        end

        context "with a dependency group instead" do
          let(:section) { "[dependency-groups]" }

          it "honors the pin required by the dependency group's extra" do
            expect(resolver.latest_resolvable_version).to be_nil
          end
        end
      end

      context "when a stale via annotation omits the pinned dependent" do
        let(:constraints_file) do
          Dependabot::DependencyFile.new(
            name: "constraints.txt",
            content: "idna==3.6\npydantic==2.13.5\npydantic-core==2.46.5\n    # via idna\n"
          )
        end

        it "still checks the omitted dependent and blocks the incompatible bump" do
          expect(resolver.latest_resolvable_version).to be_nil
        end
      end

      context "when the pinned dependent has a platform marker" do
        let(:constraints_file) do
          Dependabot::DependencyFile.new(
            name: "constraints.txt",
            content: "pydantic==2.13.5 ; sys_platform == 'linux'\npydantic-core==2.46.5\n"
          )
        end

        it "still blocks the incompatible core update" do
          expect(resolver.latest_resolvable_version).to be_nil
        end
      end

      context "when an unrelated pin lookup times out on the same host" do
        let(:constraints_file) do
          Dependabot::DependencyFile.new(
            name: "constraints.txt",
            content: "idna==3.6\npydantic==2.13.5\npydantic-core==2.46.5\n"
          )
        end

        it "still checks the next dependent and blocks the incompatible bump" do
          allow(Excon).to receive(:get).and_call_original
          allow(Excon).to receive(:get)
            .with("https://pypi.org/pypi/idna/3.6/json/", anything)
            .and_raise(Excon::Error::Timeout.new("read timeout"))

          expect(resolver.latest_resolvable_version).to be_nil
          expect(a_request(:get, "https://pypi.org/pypi/pydantic/2.13.5/json/")).to have_been_made
        ensure
          Dependabot::RegistryClient.clear_cache!
        end
      end
    end

    context "when the latest version requires a newer exact pin" do
      let(:dependency_name) { "pydantic" }
      let(:dependency_version) { "2.13.5" }

      before { stub_versions("pydantic", %w(2.13.5 2.14.4)) }

      context "when the requirement belongs to an extra" do
        before do
          stub_requires_dist(
            "pydantic", "2.14.4", ["pydantic-core==2.50.5; python_version >= '3.0' and extra == 'feature'"]
          )
        end

        it "leaves an unrequested extra out of the compatibility check" do
          expect(resolver.latest_resolvable_version.to_s).to eq("2.14.4")
        end

        context "when the manifest selects the extra" do
          let(:dependency_files) do
            super() + [Dependabot::DependencyFile.new(name: "requirements.txt", content: "pydantic[feature]\n")]
          end

          it "blocks the standalone bump and finds the required companion" do
            expect(resolver.latest_resolvable_version).to be_nil
            expect(coupled_update.peers.map(&:version)).to eq(["2.50.5"])
          end
        end
      end

      it "returns the pin that must be updated with it" do
        expect(resolver.latest_resolvable_version).to be_nil

        expect(coupled_update.version).to eq(Dependabot::Python::Version.new("2.14.4"))
        expect(coupled_update.peers.map { |peer| [peer.name, peer.previous_version, peer.version] })
          .to eq([%w(pydantic-core 2.46.5 2.50.5)])
        expect(coupled_update.peers.first.requirements.first)
          .to include(file: "constraints.txt", requirement: "==2.50.5")
      end

      it "uses extras activated by an unchanged pin when discovering a required companion" do
        stub_requires_dist("requests", "2.31.0", ["pydantic[feature]>=2"])
        stub_requires_dist("pydantic", "2.14.4", ["pydantic-core==2.50.5; extra == 'feature'"])

        expect(resolver.latest_resolvable_version).to be_nil
        expect(coupled_update.peers.map(&:version)).to eq(["2.50.5"])
      end

      it "checks the companion's requirements for extras activated by an unchanged pin" do
        stub_requires_dist("requests", "2.31.0", ["pydantic-core[feature]>=2"])
        stub_requires_dist("pydantic-core", "2.50.5", ["idna>=4; extra == 'feature'"])

        expect(coupled_update).to be_nil
      end

      it "blocks a standalone update that activates an unchecked extra on an unchanged pin" do
        stub_requires_dist("pydantic", "2.14.4", ["pydantic-core[feature]==2.46.5"])
        stub_requires_dist("pydantic-core", "2.46.5", ["idna>=4; extra == 'feature'"])

        expect(resolver.latest_resolvable_version).to be_nil
      end

      it "finds an eligible equivalent release that satisfies the compound specifier" do
        stub_versions("pydantic-core", %w(2.46.5 2.50.5.0))
        stub_requires_dist("pydantic", "2.14.4", ["pydantic-core (==2.50.5,>=2.0)"])
        stub_requires_dist("pydantic-core", "2.50.5.0", [])

        expect(coupled_update.peers.map(&:version)).to eq(["2.50.5.0"])
      end

      it "does not treat an equivalent release as satisfying arbitrary equality" do
        stub_versions("pydantic-core", %w(2.46.5 2.50.5.0))
        stub_requires_dist("pydantic", "2.14.4", ["pydantic-core===2.50.5"])

        expect(coupled_update).to be_nil
      end

      it "does not update the candidate when its own metadata returns 503" do
        stub_request(:get, "https://pypi.org/pypi/pydantic/2.14.4/json/").to_return(status: 503)

        expect(resolver.latest_resolvable_version).to be_nil
        expect(coupled_update).to be_nil
      end

      it "does not assume the candidate has no requirements when its metadata returns 404" do
        stub_request(:get, "https://pypi.org/pypi/pydantic/2.14.4/json/").to_return(status: 404)

        expect(resolver.latest_resolvable_version).to be_nil
        expect(coupled_update).to be_nil
      end

      it "rejects a companion release that does not support the project's Python" do
        stub_request(:get, "https://pypi.org/simple/pydantic-core/").to_return(
          status: 200,
          body: '<a href="https://files.example.com/pydantic_core-2.50.5.tar.gz" ' \
                'data-requires-python="&gt;=3.12">pydantic_core-2.50.5.tar.gz</a>'
        )
        expect(coupled_update).to be_nil
      end

      it "skips a companion when release metadata cannot be fetched" do
        stub_request(:get, "https://pypi.org/simple/pydantic-core/").to_return(status: 503)
        allow(Dependabot.logger).to receive(:warn)
        expect(coupled_update).to be_nil
        expect(Dependabot.logger).to have_received(:warn).with(/Skipping pydantic-core in coupled update/)
      end

      it "rejects an unchanged pin that requires the old companion" do
        stub_requires_dist("requests", "2.31.0", ["pydantic-core<2.50.5"])
        expect(coupled_update).to be_nil
      end

      it "does not downgrade a companion to satisfy the newer lead" do
        stub_versions("pydantic-core", %w(2.40.0 2.46.5 2.50.5))
        stub_requires_dist("pydantic", "2.14.4", ["pydantic-core==2.40.0"])
        stub_requires_dist("pydantic-core", "2.40.0", [])

        expect(coupled_update).to be_nil
      end

      context "when a root requirements file pins another package" do
        let(:dependency_files) do
          super() + [Dependabot::DependencyFile.new(
            name: "requirements.txt", content: "-c constraints.txt\npydantic\nflask==3.1.0\n"
          )]
        end

        it "does not couple a companion that pin rejects" do
          stub_requires_dist("flask", "3.1.0", ["pydantic-core<2.50.5"])

          expect(coupled_update).to be_nil
        end

        it "still couples a companion that pin allows" do
          stub_requires_dist("flask", "3.1.0", [])

          expect(coupled_update.peers.map(&:version)).to eq(["2.50.5"])
        end

        it "does not couple a companion that requires a different version of that pin" do
          stub_requires_dist("flask", "3.1.0", [])
          stub_requires_dist("pydantic-core", "2.50.5", ["flask>=4"])

          expect(coupled_update).to be_nil
        end
      end

      context "when setup.cfg pins another package" do
        let(:dependency_files) do
          super() + [Dependabot::DependencyFile.new(
            name: "setup.cfg", content: "[options]\ninstall_requires =\n    flask==3.1.0\n"
          )]
        end

        it "does not couple a companion that pin rejects" do
          stub_requires_dist("flask", "3.1.0", ["pydantic-core<2.50.5"])

          expect(coupled_update).to be_nil
        end
      end

      it "rejects a transitive conflict with another pinned dependency" do
        stub_requires_dist("pydantic-core", "2.50.5", ["idna>=4"])
        expect(coupled_update).to be_nil
      end

      context "when the candidate requires an extra on the companion" do
        before do
          stub_requires_dist("pydantic", "2.14.4", ["pydantic-core[feature]==2.50.5"])
          stub_requires_dist("pydantic-core", "2.50.5", ["idna>=4; extra == 'feature'"])
        end

        it "does not accept an unchecked requirement on another pin" do
          expect(coupled_update).to be_nil
        end
      end

      it "allows coupling when the extra-activating requirement does not apply" do
        stub_requires_dist(
          "pydantic", "2.14.4", ["pydantic-core==2.50.5", "pydantic-core[feature]; python_version < '3.0'"]
        )
        stub_requires_dist("pydantic-core", "2.50.5", ["idna>=4; extra == 'feature'"])

        expect(coupled_update.peers.map(&:version)).to eq(["2.50.5"])
      end

      it "does not drop a companion requirement qualified by a target platform" do
        stub_requires_dist("pydantic", "2.14.4", ["pydantic-core==2.50.5; sys_platform == 'linux'"])

        expect(resolver.latest_resolvable_version).to be_nil
        expect(coupled_update.peers.first.version).to eq("2.50.5")
      end

      context "when a pyproject pin constrains the companion" do
        let(:parsed_dependencies) do
          Dependabot::Python::FileParser.new(dependency_files: [constraints_file], source: nil).parse
        end
        let(:dependency_files) do
          super() + [Dependabot::DependencyFile.new(name: "pyproject.toml", content: pyproject_content)]
        end
        let(:pyproject_content) { "[project]\nname = 'my-project'\ndependencies = ['other-package==1.0']\n" }

        before { stub_requires_dist("other-package", "1.0", ["pydantic-core<2.50.5"]) }

        it "does not update the companion past that pin's supported range" do
          expect(coupled_update).to be_nil
        end

        context "with the pin in optional dependencies" do
          let(:pyproject_content) do
            "[project]\nname = 'my-project'\n[project.optional-dependencies]\nfeature = ['other-package==1.0']\n"
          end

          it "does not update the companion past that pin's supported range" do
            expect(coupled_update).to be_nil
          end
        end

        context "with the pin in a dependency group" do
          let(:pyproject_content) do
            "[project]\nname = 'my-project'\n[dependency-groups]\ndev = ['other-package==1.0']\n"
          end

          it "does not update the companion past that pin's supported range" do
            expect(coupled_update).to be_nil
          end
        end
      end

      context "when a pip-compile output also contains the companion pin" do
        let(:dependency_files) do
          super() + [
            Dependabot::DependencyFile.new(name: "requirements.in", content: "requests\n"),
            Dependabot::DependencyFile.new(
              name: "requirements.txt",
              content: "requests==2.31.0\npydantic-core==2.46.5\n"
            )
          ]
        end

        it "does not leave an old companion pin in the generated file" do
          expect(coupled_update).to be_nil
        end
      end

      context "when the companion is also pinned in another requirements file" do
        let(:dependency_files) { super() + [requirements_file] }
        let(:requirements_file) do
          Dependabot::DependencyFile.new(
            name: "requirements.txt",
            content: "-c constraints.txt\npydantic-core==2.46.5\n"
          )
        end

        context "when the companion is also listed without a version" do
          let(:dependency_files) do
            super() + [Dependabot::DependencyFile.new(
              name: "requirements.txt",
              content: "-c constraints.txt\npydantic-core\n"
            )]
          end

          it "updates the exact pin and preserves the unversioned declaration" do
            requirements = coupled_update.peers.first.requirements.to_h { |req| [req.file, req.requirement_string] }
            expect(requirements).to eq("requirements.txt" => nil, "constraints.txt" => "==2.50.5")
          end
        end

        it "does not leave the second pin unchanged in a coupled update" do
          expect(coupled_update).to be_nil
        end
      end

      context "when only an older release fixes the advisory" do
        let(:security_advisories) do
          [Dependabot::SecurityAdvisory.new(
            dependency_name: dependency_name,
            package_manager: "pip",
            safe_versions: ["==2.14.4"]
          )]
        end

        before do
          stub_versions("pydantic", %w(2.13.5 2.14.4 2.15.0))
          stub_requires_dist("pydantic", "2.15.0", ["pydantic-core==2.50.5"])
        end

        it "couples the actual fix instead of the vulnerable latest release" do
          expect(resolver.lowest_resolvable_security_fix_version).to be_nil
          expect(coupled_update.version.to_s).to eq("2.14.4")
        end
      end

      context "when the constraints file uses pip hashes" do
        let(:constraints_file) do
          Dependabot::DependencyFile.new(
            name: "constraints.txt",
            content: "pydantic==2.13.5 \\\n    --hash=sha256:abc\n" \
                     "pydantic-core==2.46.5 --hash=sha256:def\n    # via pydantic\n"
          )
        end

        it "still detects the coupled pins" do
          expect(coupled_update.peers.map(&:name)).to eq(["pydantic-core"])
        end
      end
    end

    context "when metadata for a pinned dependent is unavailable" do
      let(:dependency_name) { "idna" }
      let(:dependency_version) { "3.6" }
      let(:security_advisories) do
        [Dependabot::SecurityAdvisory.new(
          dependency_name: "idna",
          package_manager: "pip",
          vulnerable_versions: [Dependabot::Python::Requirement.new("<3.7")]
        )]
      end

      before do
        stub_versions("idna", %w(3.6 3.7))
        stub_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/").to_return(status: 503)
        allow(Dependabot.logger).to receive(:warn)
      end

      it "skips that pin with a warning" do
        expect(resolver.lowest_resolvable_security_fix_version.to_s).to eq("3.7")
        expect(Dependabot.logger).to have_received(:warn)
          .with(/Skipping requests==2.31.0 in compatibility check for idna: metadata unavailable/)
      end

      it "shares successful and failed release metadata lookups across resolvers in the same job" do
        options = resolver_options.merge(metadata_cache: {})
        2.times do
          expect(described_class.new(**options).latest_resolvable_version).to eq(Dependabot::Python::Version.new("3.7"))
        end

        expect(a_request(:get, "https://pypi.org/pypi/pydantic/2.13.5/json/")).to have_been_made.once
        expect(a_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/")).to have_been_made.once
      end

      it "counts consecutive failures, resetting after a successful lookup" do
        failures = { "https://pypi.org/simple/" => 2 }
        stub_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/").to_return(
          status: 200, body: { info: { requires_dist: ["idna (<4,>=2.5)"] } }.to_json
        )

        described_class.new(**resolver_options, metadata_failures: failures).latest_resolvable_version

        expect(failures).to eq("https://pypi.org/simple/" => 0)
      end

      context "when the index is repeatedly unavailable" do
        let(:constraints_file) do
          file = super().dup
          file.content += "flask==3.1.0\n"
          file
        end

        it "bounds peer requests without skipping the security candidate's metadata" do
          stub_request(:get, %r{\Ahttps://pypi.org/pypi/(pydantic|pydantic-core|requests)/})
            .to_return(status: 503)

          expect(resolver.lowest_resolvable_security_fix_version.to_s).to eq("3.7")
          expect(a_request(:get, "https://pypi.org/pypi/flask/3.1.0/json/")).not_to have_been_made
          expect(a_request(:get, "https://pypi.org/pypi/idna/3.7/json/")).to have_been_made.once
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
