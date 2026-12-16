# typed: false
# Sorbet cannot resolve child-context Python/version fixtures. https://srb.help/7003
# frozen_string_literal: true

require "spec_helper"
require "dependabot/credential"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/git_commit_checker"
require "dependabot/package/release_cooldown_options"
require "dependabot/python/update_checker/latest_version_finder"

RSpec.describe Dependabot::Python::UpdateChecker::LatestVersionFinder do
  before do
    stub_request(:get, pypi_url)
      .with(headers: { "Accept" => registry_accept })
      .to_return(status: 200, body: pypi_response)
  end

  let(:pypi_url) { "https://pypi.org/simple/luigi/" }
  let(:registry_accept) do
    if pypi_url.start_with?("https://pypi.org/", "https://pypi.python.org/")
      "text/html"
    else
      "application/vnd.pypi.simple.v1+json, " \
        "application/vnd.pypi.simple.v1+html;q=0.2, text/html;q=0.01"
    end
  end
  let(:pypi_response) { fixture("pypi", "pypi_simple_response.html") }
  let(:finder) do
    described_class.new(
      dependency: dependency,
      dependency_files: dependency_files,
      credentials: credentials,
      ignored_versions: ignored_versions,
      raise_on_ignored: raise_on_ignored,
      security_advisories: security_advisories,
      cooldown_options: cooldown_options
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
  let(:raise_on_ignored) { false }
  let(:security_advisories) { [] }
  let(:cooldown_options) { nil }
  let(:dependency_files) { [requirements_file] }
  let(:pipfile) do
    Dependabot::DependencyFile.new(
      name: "Pipfile",
      content: fixture("pipfile_files", pipfile_fixture_name)
    )
  end
  let(:pipfile_fixture_name) { "exact_version" }
  let(:pyproject) do
    Dependabot::DependencyFile.new(
      name: "pyproject.toml",
      content: fixture("pyproject_files", pyproject_fixture_name)
    )
  end
  let(:pyproject_fixture_name) { "poetry_exact_requirement.toml" }
  let(:requirements_file) do
    Dependabot::DependencyFile.new(
      name: "requirements.txt",
      content: fixture("requirements", requirements_fixture_name)
    )
  end
  let(:requirements_fixture_name) { "version_specified.txt" }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: dependency_version,
      requirements: dependency_requirements,
      package_manager: "pip"
    )
  end
  let(:dependency_name) { "luigi" }
  let(:dependency_version) { "2.0.0" }
  let(:dependency_requirements) do
    [{
      file: "requirements.txt",
      requirement: "==2.0.0",
      groups: [],
      source: nil
    }]
  end

  describe "selection from typed distribution metadata" do
    let(:dependency_name) { "demo" }
    let(:dependency_version) { "1.0.0" }
    let(:credentials) { [] }
    let(:pypi_url) { "https://registry.example.test/simple/demo/" }
    let(:dependency_files) do
      [Dependabot::DependencyFile.new(
        name: "requirements.txt", content: "--index-url https://registry.example.test/simple/\ndemo==1.0.0\n"
      )]
    end
    let(:cooldown_options) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7) }
    let(:pypi_response) do
      JSON.generate(
        "files" => [
          { "filename" => "demo-3.0.0.whl", "requires-python" => ">=3.8", "upload-time" => "2024-06-14T00:00:00Z" },
          { "filename" => "demo-2.0.0.whl", "requires-python" => ">=3.10",
            "upload-time" => "2024-05-01T00:00:00Z" },
          { "filename" => "demo-2.0.0.tar.gz", "requires-python" => ">=3.8", "upload-time" => "2024-05-01T00:00:00Z",
            "yanked" => "Broken source archive" },
          { "filename" => "demo-1.5.0.whl", "requires-python" => ">=3.8",
            "upload-time" => "2024-05-01T00:00:00Z" }
        ]
      )
    end

    before do
      allow(Time).to receive(:now).and_return(Time.utc(2024, 6, 15))
      stub_request(:get, pypi_url)
        .with(headers: { "Accept" => registry_accept })
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/vnd.pypi.simple.v1+json" },
          body: pypi_response
        )
    end

    it "uses each file's language requirements, withdrawal status, and publication date" do
      expect(finder.eligible_releases(language_version: "3.9").map { |release| release.version.to_s }).to eq(["1.5.0"])
      expect(finder.latest_version(language_version: "3.9")).to eq(Dependabot::Python::Version.new("1.5.0"))
    end

    context "with a security advisory" do
      let(:security_advisories) do
        [Dependabot::SecurityAdvisory.new(
          dependency_name: dependency_name, package_manager: "pip", vulnerable_versions: ["< 1.5.0"]
        )]
      end

      it "retains the minimum eligible security fix" do
        expect(finder.lowest_security_fix_version(language_version: "3.9"))
          .to eq(Dependabot::Python::Version.new("1.5.0"))
      end
    end
  end

  describe "cooldown with an extra index that serves only HTML" do
    let(:dependency_name) { "demo" }
    let(:dependency_version) { "1.0.0" }
    let(:dependency_requirements) { [{ file: "requirements.txt", requirement: "==1.0.0", groups: [], source: nil }] }
    let(:dependency_files) do
      [Dependabot::DependencyFile.new(name: "requirements.txt", content: "demo==1.0.0\n")]
    end
    let(:credentials) do
      [Dependabot::Credential.new(
        { "type" => "python_index", "index-url" => "https://mirror.example.test/simple" }
      )]
    end
    let(:cooldown_options) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7) }
    let(:pypi_url) { "https://pypi.org/simple/demo/" }

    before do
      allow(Time).to receive(:now).and_return(Time.utc(2024, 6, 15))
      stub_request(:get, "https://pypi.org/pypi/demo/json").to_return(
        status: 200,
        body: JSON.generate(
          "releases" => {
            "1.0.0" => [{ "upload_time" => "2024-01-01T00:00:00Z" }],
            "1.1.0" => [{ "upload_time" => "2024-05-01T00:00:00Z" }],
            "1.2.0rc1" => [{ "upload_time" => "2024-05-20T00:00:00Z" }],
            "1.2.0" => [{ "upload_time" => "2024-06-14T00:00:00Z" }]
          }
        )
      )
      stub_request(:get, "https://mirror.example.test/simple/demo/").to_return(
        status: 200,
        headers: { "Content-Type" => "text/html" },
        body: '<a href="demo-1.0.0.tar.gz">demo-1.0.0.tar.gz</a>' \
              '<a href="demo-1.1.0.tar.gz">demo-1.1.0.tar.gz</a>' \
              '<a href="demo-1.2.0.tar.gz">demo-1.2.0.tar.gz</a>'
      )
    end

    it "holds back a version in cooldown even though the mirror has no date for it" do
      expect(finder.latest_version).to eq(Dependabot::Python::Version.new("1.1.0"))
      expect(dependency.metadata[:cooldown_date_unavailable]).to be_nil
    end
  end

  describe "#latest_version" do
    subject(:latest_version) { finder.latest_version }

    it { is_expected.to eq(Gem::Version.new("2.6.0")) }

    context "when the pypi link resolves to a redirect" do
      let(:redirect_url) { "https://pypi.org/LuiGi/json" }

      before do
        stub_request(:get, pypi_url)
          .to_return(status: 302, headers: { "Location" => redirect_url })
        stub_request(:get, redirect_url)
          .to_return(status: 200, body: pypi_response)
      end

      it { is_expected.to eq(Gem::Version.new("2.6.0")) }
    end

    context "when the pypi link fails at first" do
      before do
        stub_request(:get, pypi_url)
          .to_raise(Excon::Error::Timeout).then
          .to_return(status: 200, body: pypi_response)
      end

      it { is_expected.to eq(Gem::Version.new("2.6.0")) }
    end

    context "when the pypi link resolves to a 'Not Found' page" do
      let(:pypi_response) { "Not Found (no releases)<a href='#'>123</a>" }

      it { is_expected.to be_nil }
    end

    context "when the PyPI response includes zipped files" do
      let(:pypi_response) { fixture("pypi", "pypi_simple_response_zip.html") }

      it { is_expected.to eq(Gem::Version.new("2.6.0")) }
    end

    context "when cooldown is configured and the release date is unavailable" do
      let(:cooldown_options) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7) }
      let(:release) do
        Dependabot::Package::PackageRelease.new(
          version: Dependabot::Python::Version.new("2.6.0"),
          released_at: nil
        )
      end
      let(:package_details) do
        Dependabot::Package::PackageDetails.new(dependency: dependency, releases: [release])
      end
      let(:package_details_fetcher) do
        instance_double(Dependabot::Python::Package::PackageDetailsFetcher, fetch: package_details)
      end

      before do
        allow(Dependabot::Python::Package::PackageDetailsFetcher)
          .to receive(:new).and_return(package_details_fetcher)
      end

      it "allows the release and marks the dependency" do
        expect(latest_version).to eq(Dependabot::Python::Version.new("2.6.0"))
        expect(dependency.metadata[:cooldown_date_unavailable]).to be(true)
      end
    end

    context "when the pypi link responds with devpi-style" do
      let(:pypi_response) { fixture("pypi", "pypi_simple_response_devpi.html") }
      let(:dependency_version) { "0.9.0" }

      it { is_expected.to eq(Gem::Version.new("0.10.2")) }
    end

    context "when the latest versions have been yanked" do
      let(:pypi_response) do
        fixture("pypi", "pypi_simple_response_yanked.html")
      end

      it { is_expected.to eq(Gem::Version.new("2.4.0")) }
    end

    context "when the PyPI response includes multi-line links" do
      let(:pypi_response) do
        fixture("pypi", "pypi_simple_response_multiline.html")
      end

      it { is_expected.to eq(Gem::Version.new("2.6.0")) }

      it "returns a version with a clean string representation" do
        expect(latest_version.to_s).to eq("2.6.0")
      end
    end

    context "when the PyPI response includes data-requires-python entries" do
      let(:pypi_response) do
        fixture("pypi", "pypi_simple_response_django.html")
      end
      let(:pypi_url) { "https://pypi.org/simple/django/" }
      let(:dependency_name) { "django" }
      let(:dependency_version) { "1.2.4" }

      it { is_expected.to eq(Gem::Version.new("3.2.4")) }

      context "when a python version specified" do
        subject(:latest_python_version) { finder.latest_version(language_version: python_version) }

        context "when the latest version is allowed" do
          let(:python_version) { Dependabot::Python::Version.new("3.6.3") }

          it { is_expected.to eq(Gem::Version.new("3.2.4")) }
        end

        context "when the latest version is forbidden" do
          let(:python_version) { Dependabot::Python::Version.new("2.7.11") }

          it { is_expected.to eq(Gem::Version.new("1.11.29")) }
        end
      end
    end

    context "when the dependency name isn't normalised" do
      let(:dependency_name) { "Luigi_ext" }
      let(:pypi_url) { "https://pypi.org/simple/luigi-ext/" }
      let(:pypi_response) do
        fixture("pypi", "pypi_simple_response_underscore.html")
      end

      it { is_expected.to eq(Gem::Version.new("2.6.0")) }

      context "when containing spaces" do
        let(:pypi_response) do
          fixture("pypi", "pypi_simple_response_space.html")
        end

        it { is_expected.to eq(Gem::Version.new("2.6.0")) }
      end
    end

    context "when the dependency name includes extras" do
      let(:dependency_name) { "luigi[toml]" }

      it { is_expected.to eq(Gem::Version.new("2.6.0")) }
    end

    context "when the user's current version is a pre-release" do
      let(:dependency_version) { "2.6.0a1" }
      let(:dependency_requirements) do
        [{
          file: "requirements.txt",
          requirement: "==2.6.0a1",
          groups: [],
          source: nil
        }]
      end

      it { is_expected.to eq(Gem::Version.new("2.7.0b1")) }

      context "with a local version" do
        let(:dependency_version) { "2.6.0a1+local.1" }

        it { is_expected.to eq(Gem::Version.new("2.7.0b1")) }
      end
    end

    context "when raise_on_ignored is enabled and later versions are allowed" do
      let(:raise_on_ignored) { true }

      it "doesn't raise an error" do
        expect { latest_version }.not_to raise_error
      end
    end

    context "when the user is on the latest version" do
      let(:dependency_version) { "2.6.0" }

      it { is_expected.to eq(Gem::Version.new("2.6.0")) }

      context "when raise_on_ignored is enabled" do
        let(:raise_on_ignored) { true }

        it "doesn't raise an error" do
          expect { latest_version }.not_to raise_error
        end
      end
    end

    context "when the dependency version isn't known" do
      let(:dependency_version) { nil }

      context "when raise_on_ignored is enabled" do
        let(:raise_on_ignored) { true }

        it "doesn't raise an error" do
          expect { latest_version }.not_to raise_error
        end
      end
    end

    context "when the user is ignoring all later versions" do
      let(:ignored_versions) { ["> 2.0.0"] }

      it { is_expected.to eq(Gem::Version.new("2.0.0")) }

      context "when raise_on_ignored is enabled" do
        let(:raise_on_ignored) { true }

        it "raises an error" do
          expect { latest_version }.to raise_error(Dependabot::AllVersionsIgnored)
        end
      end
    end

    context "when the user is ignoring the latest version" do
      let(:ignored_versions) { [">= 2.0.0.a, < 3.0"] }

      it { is_expected.to eq(Gem::Version.new("1.3.0")) }
    end

    context "when the current requirement has a pre-release requirement" do
      let(:dependency_version) { nil }
      let(:dependency_requirements) do
        [{
          file: "requirements.txt",
          requirement: ">=2.6.0a1",
          groups: [],
          source: nil
        }]
      end

      it { is_expected.to eq(Gem::Version.new("2.7.0b1")) }
    end

    context "with a Pipfile with no source" do
      let(:pipfile_fixture_name) { "no_source" }
      let(:dependency_files) { [pipfile] }

      it { is_expected.to eq(Gem::Version.new("2.6.0")) }
    end

    context "with a custom index-url" do
      let(:pypi_url) do
        "https://pypi.weasyldev.com/weasyl/source/+simple/luigi/"
      end

      context "when setting in a pip.conf file" do
        let(:dependency_files) do
          [
            Dependabot::DependencyFile.new(
              name: "pip.conf",
              content: fixture("pip_conf_files", "custom_index")
            )
          ]
        end

        it { is_expected.to eq(Gem::Version.new("2.6.0")) }

        context "with auth details that need handling carefully" do
          let(:dependency_files) do
            [
              Dependabot::DependencyFile.new(
                name: "pip.conf",
                content: fixture("pip_conf_files", "custom_index_double_at")
              )
            ]
          end

          it { is_expected.to eq(Gem::Version.new("2.6.0")) }
        end
      end

      context "when setting in a requirements.txt file" do
        let(:requirements_fixture_name) { "custom_index.txt" }
        let(:dependency_files) { [requirements_file] }

        it { is_expected.to eq(Gem::Version.new("2.6.0")) }

        context "when distributions have different Python requirements" do
          subject(:latest_python_version) do
            finder.latest_version(language_version: Dependabot::Python::Version.new("3.8"))
          end

          let(:pypi_response) do
            JSON.dump(
              "meta" => { "api-version" => "1.1" },
              "files" => [
                {
                  "filename" => "luigi-3.0.0-py3-none-any.whl",
                  "url" => "../files/a.whl",
                  "requires-python" => ">=4.0",
                  "yanked" => false
                },
                {
                  "filename" => "luigi-3.0.0.tar.gz",
                  "url" => "../files/z.tar.gz",
                  "requires-python" => ">=3.8",
                  "yanked" => false
                }
              ]
            )
          end

          before do
            stub_request(:get, pypi_url)
              .with(headers: { "Accept" => registry_accept })
              .to_return(
                status: 200,
                headers: { "Content-Type" => "application/vnd.pypi.simple.v1+json" },
                body: pypi_response
              )
          end

          it { is_expected.to eq(Gem::Version.new("3.0.0")) }
        end

        context "when the url is invalid" do
          let(:requirements_fixture_name) { "custom_index_invalid.txt" }

          it "raises a helpful error" do
            error_class = Dependabot::DependencyFileNotResolvable
            expect { latest_version }
              .to raise_error(error_class) do |error|
                expect(error.message)
                  .to eq("Invalid URL: https://redacted@pypi.weasyldev.com/weasyl/source/+simple/")
              end
          end
        end

        context "when the url is invalid (env)" do
          let(:requirements_fixture_name) { "custom_index_invalid_env.txt" }

          it "raises a helpful error" do
            error_class = Dependabot::DependencyFileNotResolvable
            expect { latest_version }
              .to raise_error(error_class) do |error|
                expect(error.message)
                  .to eq("Invalid URL: $PIP_INDEX_URL/")
              end
          end
        end

        context "when the url is valid" do
          let(:requirements_fixture_name) { "custom_index_valid.txt" }
          let(:dependency_files) { [requirements_file] }

          it { is_expected.to eq(Gem::Version.new("2.6.0")) }
        end
      end

      context "when setting in a Pipfile" do
        let(:pipfile_fixture_name) { "private_source" }
        let(:dependency_files) { [pipfile] }
        let(:pypi_url) { "https://some.internal.registry.com/pypi/luigi/" }

        it { is_expected.to eq(Gem::Version.new("2.6.0")) }

        context "when the file name is unparseable" do
          let(:pipfile_fixture_name) { "unparseable" }
          let(:pypi_url) { "https://pypi.org/simple/luigi/" }

          it { is_expected.to eq(Gem::Version.new("2.6.0")) }
        end

        context "when url returns 403 status" do
          let(:pypi_base_url) { "https://some.internal.registry.com/pypi/" }

          before do
            stub_request(:get, pypi_url)
              .to_return(status: 403, body: pypi_response)
          end

          context "when the base URL also returns 403 status" do
            before do
              stub_request(:get, pypi_base_url)
                .to_return(status: 403, body: pypi_response)
            end

            it "raises a helpful error" do
              error_class = Dependabot::PrivateSourceAuthenticationFailure
              expect { latest_version }
                .to raise_error(error_class) do |error|
                  expect(error.source)
                    .to eq("https://some.internal.registry.com/pypi/")
                end
            end
          end

          context "when the base URL returns 200 status" do
            before do
              stub_request(:get, pypi_base_url)
                .to_return(status: 400, body: pypi_response)
            end

            it { is_expected.to eq(Gem::Version.new("2.6.0")) }
          end
        end
      end

      context "when an index url set in a pyproject.toml" do
        let(:pyproject_fixture_name) { "private_source.toml" }
        let(:dependency_files) { [pyproject] }
        let(:pypi_url) { "https://some.internal.registry.com/pypi/luigi/" }

        it { is_expected.to eq(Gem::Version.new("2.6.0")) }
      end

      context "when an index url set in credentials" do
        let(:credentials) do
          [Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://pypi.weasyldev.com/weasyl/source/+simple",
              "replaces-base" => true
            }
          )]
        end

        it { is_expected.to eq(Gem::Version.new("2.6.0")) }

        context "with credentials passed as a token" do
          before do
            stub_request(:get, pypi_url).to_return(status: 404, body: "")
            stub_request(:get, pypi_url)
              .with(basic_auth: %w(user pass))
              .to_return(status: 200, body: pypi_response)
          end

          let(:credentials) do
            [Dependabot::Credential.new(
              {
                "type" => "python_index",
                "index-url" => "https://pypi.weasyldev.com/weasyl/source/+simple",
                "token" => "user:pass",
                "replaces-base" => true
              }
            )]
          end

          it { is_expected.to eq(Gem::Version.new("2.6.0")) }
        end
      end
    end

    context "with an extra-index-url" do
      let(:extra_url) do
        "https://pypi.weasyldev.com/weasyl/source/+simple/luigi/"
      end
      let(:extra_response) do
        fixture("pypi", "pypi_simple_response_extra.html")
      end

      before do
        stub_request(:get, extra_url)
          .to_return(status: 200, body: extra_response)
      end

      context "when an extra index is set in a pip.conf file" do
        let(:dependency_files) do
          [
            Dependabot::DependencyFile.new(
              name: "pip.conf",
              content: fixture("pip_conf_files", "extra_index")
            )
          ]
        end

        its(:to_s) { is_expected.to eq("3.0.0+weasyl.2") }

        context "when config file includes environment variables" do
          let(:dependency_files) do
            [
              Dependabot::DependencyFile.new(
                name: "pip.conf",
                content: fixture("pip_conf_files", "extra_index_env_variable")
              )
            ]
          end

          it "raises a helpful error" do
            error_class = Dependabot::PrivateSourceAuthenticationFailure
            expect { latest_version }
              .to raise_error(error_class) do |error|
                expect(error.source)
                  .to eq(
                    "https://pypi.weasyldev.com/${SECURE_NAME}" \
                    "/source/+simple/"
                  )
              end
          end

          context "when environment variables are provided as a config variable" do
            let(:credentials) do
              [Dependabot::Credential.new(
                {
                  "type" => "python_index",
                  "index-url" => "https://pypi.weasyldev.com/weasyl/" \
                                 "source/+simple",
                  "replaces-base" => false
                }
              )]
            end

            its(:to_s) { is_expected.to eq("3.0.0+weasyl.2") }

            context "with a gemfury style" do
              let(:credentials) do
                [Dependabot::Credential.new(
                  {
                    "type" => "python_index",
                    "index-url" => "https://pypi.weasyldev.com/source/+simple"
                  }
                )]
              end
              let(:url) { "https://pypi.weasyldev.com/source/+simple/luigi/" }

              before do
                stub_request(:get, url)
                  .to_return(status: 200, body: extra_response)
              end

              its(:to_s) { is_expected.to eq("3.0.0+weasyl.2") }
            end
          end
        end
      end

      context "when environment variables are set in a requirements.txt file" do
        let(:dependency_files) do
          [
            Dependabot::DependencyFile.new(
              name: "requirements.txt",
              content: fixture("requirements", "extra_index.txt")
            )
          ]
        end

        its(:to_s) { is_expected.to eq("3.0.0+weasyl.2") }

        context "when request times out" do
          before do
            stub_request(:get, extra_url).to_raise(Excon::Error::Timeout)
          end

          it "raises a helpful error" do
            error_class = Dependabot::PrivateSourceTimedOut
            expect { latest_version }
              .to raise_error(error_class) do |error|
                expect(error.source)
                  .to eq("https://pypi.weasyldev.com/weasyl/source/+simple/")
              end
          end
        end
      end

      context "when credentials are set" do
        let(:credentials) do
          [Dependabot::Credential.new(
            {
              "type" => "python_index",
              "index-url" => "https://pypi.weasyldev.com/weasyl/source/+simple",
              "replaces-base" => false
            }
          )]
        end

        its(:to_s) { is_expected.to eq("3.0.0+weasyl.2") }

        context "when the request times out" do
          before do
            stub_request(:get, extra_url).to_raise(Excon::Error::Timeout)
          end

          it "raises a helpful error" do
            error_class = Dependabot::PrivateSourceTimedOut
            expect { latest_version }
              .to raise_error(error_class) do |error|
                expect(error.source)
                  .to eq("https://pypi.weasyldev.com/weasyl/source/+simple/")
              end
          end
        end
      end
    end
  end

  describe "#latest_version_with_no_unlock" do
    subject(:latest_version_with_no_unlock) { finder.latest_version_with_no_unlock }

    let(:dependency) do
      Dependabot::Dependency.new(
        name: dependency_name,
        version: version,
        requirements: requirements,
        package_manager: "pip"
      )
    end
    let(:requirements) do
      [{ file: "req.txt", requirement: req_string, groups: [], source: nil }]
    end

    context "with no requirement" do
      let(:req_string) { nil }
      let(:version) { nil }

      it { is_expected.to eq(Gem::Version.new("2.6.0")) }

      context "when the user is ignoring the latest version" do
        let(:ignored_versions) { [">= 2.0.0.a, < 3.0"] }

        it { is_expected.to eq(Gem::Version.new("1.3.0")) }
      end

      context "when the latest versions have been yanked" do
        let(:pypi_response) do
          fixture("pypi", "pypi_simple_response_yanked.html")
        end

        it { is_expected.to eq(Gem::Version.new("2.4.0")) }
      end

      context "when the PyPI response includes data-requires-python entries" do
        let(:pypi_response) do
          fixture("pypi", "pypi_simple_response_django.html")
        end
        let(:pypi_url) { "https://pypi.org/simple/django/" }
        let(:dependency_name) { "django" }
        let(:dependency_version) { "1.2.4" }

        it { is_expected.to eq(Gem::Version.new("3.2.4")) }

        context "when a python version specified" do
          subject do
            finder.latest_version_with_no_unlock(language_version: python_version)
          end

          context "when the latest version is allowed" do
            let(:python_version) { Dependabot::Python::Version.new("3.6.3") }

            it { is_expected.to eq(Gem::Version.new("3.2.4")) }
          end

          context "when the latest version is forbidden" do
            let(:python_version) { Dependabot::Python::Version.new("2.7.11") }

            it { is_expected.to eq(Gem::Version.new("1.11.29")) }
          end
        end
      end
    end

    context "with an equality string" do
      let(:req_string) { "==2.0.0" }
      let(:version) { "2.0.0" }

      it { is_expected.to eq(Gem::Version.new("2.0.0")) }
    end

    context "with a >= string" do
      let(:req_string) { ">=2.0.0" }
      let(:version) { nil }

      it { is_expected.to eq(Gem::Version.new("2.6.0")) }
    end

    context "with a full range string" do
      let(:req_string) { ">=2.0.0,<2.5.0" }
      let(:version) { nil }

      it { is_expected.to eq(Gem::Version.new("2.4.0")) }
    end

    context "with a ~= string" do
      let(:req_string) { "~=2.0.0" }
      let(:version) { nil }

      it { is_expected.to eq(Gem::Version.new("2.0.1")) }
    end

    context "with multiple requirements" do
      let(:requirements) do
        [
          { file: "req.txt", requirement: req1, groups: [], source: nil },
          { file: "req2.txt", requirement: req2, groups: [], source: nil }
        ]
      end
      let(:req1) { "~=2.0" }
      let(:req2) { "<=2.5.0" }
      let(:version) { nil }

      it { is_expected.to eq(Gem::Version.new("2.5.0")) }
    end
  end

  describe "#lowest_security_fix_version" do
    subject(:lowest_security_fix_version) { finder.lowest_security_fix_version }

    let(:dependency_version) { "2.0.0" }
    let(:security_advisories) do
      [
        Dependabot::SecurityAdvisory.new(
          dependency_name: dependency_name,
          package_manager: "pip",
          vulnerable_versions: ["<= 2.1.0"]
        )
      ]
    end

    it { is_expected.to eq(Gem::Version.new("2.1.1")) }

    describe "#security_fix_versions" do
      it "keeps distinct post-releases and caps safe candidates" do
        releases = %w(2.1.0 2.1.1 2.1.1.post1 2.1.2 2.1.3 2.1.4 2.1.5).map do |version|
          Dependabot::Package::PackageRelease.new(version: Dependabot::Python::Version.new(version))
        end
        allow(finder).to receive(:available_versions).and_return(releases)

        versions = finder.security_fix_versions

        expect(versions.map(&:to_s)).to eq(%w(2.1.1 2.1.1.post1 2.1.2 2.1.3 2.1.4))
      end

      it "deduplicates equivalent versions before limiting safe candidates" do
        releases = %w(2.1.0 2.1.1 2.1.1.0 2.1.2 2.1.3 2.1.4 2.1.5).map do |version|
          Dependabot::Package::PackageRelease.new(version: Dependabot::Python::Version.new(version))
        end
        allow(finder).to receive(:available_versions).and_return(releases)

        versions = finder.security_fix_versions

        expect(versions.length).to eq(5)
        expect(versions.map { |version| version.to_s.sub(/\.0+\z/, "") })
          .to eq(%w(2.1.1 2.1.2 2.1.3 2.1.4 2.1.5))
      end

      it "filters yanked releases before limiting safe candidates" do
        releases = (1..6).map do |minor|
          Dependabot::Package::PackageRelease.new(
            version: Dependabot::Python::Version.new("2.1.#{minor}"),
            yanked: minor == 1
          )
        end
        allow(finder).to receive(:available_versions).and_return(releases)

        versions = finder.security_fix_versions

        expect(versions.map(&:to_s)).to eq(%w(2.1.2 2.1.3 2.1.4 2.1.5 2.1.6))
      end

      it "filters Python-incompatible releases before limiting safe candidates" do
        releases = (1..6).map do |minor|
          language = if minor == 1
                       Dependabot::Package::PackageLanguage.new(
                         name: "Python",
                         requirement: Dependabot::Python::Requirement.new(">=3.12")
                       )
                     end
          Dependabot::Package::PackageRelease.new(
            version: Dependabot::Python::Version.new("2.1.#{minor}"),
            language: language
          )
        end
        allow(finder).to receive(:available_versions).and_return(releases)

        versions = finder.security_fix_versions(language_version: "3.11")

        expect(versions.map(&:to_s)).to eq(%w(2.1.2 2.1.3 2.1.4 2.1.5 2.1.6))
      end

      context "when the first candidate is ignored" do
        let(:ignored_versions) { ["==2.1.1"] }

        it "filters ignored releases before limiting safe candidates" do
          releases = (1..6).map do |minor|
            Dependabot::Package::PackageRelease.new(version: Dependabot::Python::Version.new("2.1.#{minor}"))
          end
          allow(finder).to receive(:available_versions).and_return(releases)

          versions = finder.security_fix_versions

          expect(versions.map(&:to_s)).to eq(%w(2.1.2 2.1.3 2.1.4 2.1.5 2.1.6))
        end
      end
    end

    context "when the lowest version has been yanked" do
      let(:pypi_response) do
        fixture("pypi", "pypi_simple_response_yanked.html")
      end

      it { is_expected.to eq(Gem::Version.new("2.2.0")) }
    end

    context "when the user has ignored all versions" do
      let(:ignored_versions) { ["> 0"] }

      it "returns nil" do
        expect(lowest_security_fix_version).to be_nil
      end

      context "when raise_on_ignored is enabled" do
        let(:raise_on_ignored) { true }

        it "raises an error" do
          expect { lowest_security_fix_version }.to raise_error(Dependabot::AllVersionsIgnored)
        end
      end
    end

    context "when the PyPI response includes data-requires-python entries" do
      let(:pypi_response) do
        fixture("pypi", "pypi_simple_response_django.html")
      end
      let(:pypi_url) { "https://pypi.org/simple/django/" }
      let(:dependency_name) { "django" }
      let(:dependency_version) { "1.2.4" }

      it { is_expected.to eq(Gem::Version.new("2.1.1")) }

      context "when a python version specified" do
        subject do
          finder.lowest_security_fix_version(language_version: python_version)
        end

        context "when the safe version is allowed" do
          let(:python_version) { Dependabot::Python::Version.new("3.6.3") }

          it { is_expected.to eq(Gem::Version.new("2.1.1")) }
        end

        context "when the safe version is forbidden" do
          let(:python_version) { Dependabot::Python::Version.new("2.7.11") }

          it { is_expected.to be_nil }
        end
      end
    end
  end
end
