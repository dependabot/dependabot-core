# typed: false
# frozen_string_literal: true

# Sorbet cannot resolve the registry-response fixtures defined only in child contexts.

require "octokit"
require "spec_helper"
require "dependabot/credential"
require "dependabot/dependency"
require "dependabot/npm_and_yarn/metadata_finder"
require "dependabot/pull_request_creator/message_builder/metadata_presenter"
require_common_spec "metadata_finders/shared_examples_for_metadata_finders"

RSpec.describe Dependabot::NpmAndYarn::MetadataFinder do
  subject(:finder) do
    described_class.new(dependency: dependency, credentials: credentials)
  end

  let(:dependency_name) { "etag" }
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
  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: "1.6.0",
      requirements: [
        { file: "package.json", requirement: "^1.0", groups: [], source: nil }
      ],
      package_manager: "npm_and_yarn"
    )
  end

  it_behaves_like "a dependency metadata finder"

  describe "#source_url" do
    subject(:source_url) { finder.source_url }

    let(:npm_url) { "https://registry.npmjs.org/etag" }

    before do
      stub_request(:get, npm_url + "/latest")
        .to_return(status: 200, body: npm_latest_version_response)
      stub_request(:get, npm_url)
        .to_return(status: 200, body: npm_all_versions_response)
      stub_request(:get, "https://example.come/status").to_return(
        status: 200,
        body: "Not GHES",
        headers: {}
      )
      stub_request(:get, "https://jshttp/status").to_return(status: 404)
    end

    context "when dealing with a git dependency" do
      let(:npm_all_versions_response) { nil }
      let(:npm_latest_version_response) { nil }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "d5ac0584ee9ae7bd9288220a39780f155b9ad4c8",
          requirements: [{
            file: "package.json",
            requirement: nil,
            groups: [],
            source: {
              type: "git",
              url: "https://github.com/jshttp/etag",
              branch: nil,
              ref: "master"
            }
          }],
          package_manager: "npm_and_yarn"
        )
      end

      it { is_expected.to eq("https://github.com/jshttp/etag") }

      it "doesn't hit npm" do
        source_url
        expect(WebMock).not_to have_requested(:get, npm_url)
      end
    end

    context "when the npm registry returns a bare JSON string body" do
      let(:npm_latest_version_response) { '"Not Found"' }
      let(:npm_all_versions_response) { '"Not Found"' }

      it { is_expected.to be_nil }
    end

    context "when there is a github link in the npm response" do
      let(:npm_latest_version_response) do
        fixture("npm_responses", "etag-1.0.0.json")
      end
      let(:npm_all_versions_response) do
        fixture("npm_responses", "etag.json")
      end

      it { is_expected.to eq("https://github.com/jshttp/etag") }

      it "caches the call to npm" do
        2.times { source_url }
        expect(WebMock)
          .to have_requested(:get, npm_url + "/latest").once
        expect(WebMock)
          .not_to have_requested(:get, npm_url)
      end

      context "with a monorepo that specifies a directory" do
        let(:npm_latest_version_response) do
          fixture("npm_responses", "react-dom-with-dir.json")
        end
        let(:npm_all_versions_response) do
          fixture("npm_responses", "react-dom.json")
        end

        it "includes details of the directory" do
          expect(source_url).to eq(
            "https://github.com/facebook/react/tree/HEAD/packages/react-dom"
          )
        end
      end
    end

    context "when there is a bitbucket link in the npm response" do
      let(:npm_latest_version_response) { nil }
      let(:npm_all_versions_response) do
        fixture("npm_responses", "npm_response_bitbucket.json")
      end

      it { is_expected.to eq("https://bitbucket.org/jshttp/etag") }

      it "caches the call to npm" do
        2.times { source_url }
        expect(WebMock)
          .to have_requested(:get, npm_url + "/latest").once
        expect(WebMock)
          .to have_requested(:get, npm_url).once
      end
    end

    context "when there's a link without the expected structure" do
      let(:npm_latest_version_response) { nil }
      let(:npm_all_versions_response) do
        fixture("npm_responses", "npm_response_string_link.json")
      end

      it { is_expected.to eq("https://github.com/jshttp/etag") }

      it "caches the call to npm" do
        2.times { source_url }
        expect(WebMock).to have_requested(:get, npm_url).once
      end
    end

    context "when there's a link using GitHub shorthand" do
      let(:npm_latest_version_response) { nil }
      let(:npm_all_versions_response) do
        fixture("npm_responses", "npm_response_string_shorthand.json")
      end

      it { is_expected.to eq("https://github.com/jshttp/etag") }

      it "caches the call to npm" do
        2.times { source_url }
        expect(WebMock).to have_requested(:get, npm_url).once
      end
    end

    context "when there isn't a source link in the npm response" do
      let(:npm_latest_version_response) { nil }
      let(:npm_all_versions_response) do
        fixture("npm_responses", "npm_response_no_source.json")
      end

      it { is_expected.to be_nil }

      it "caches the call to npm" do
        2.times { source_url }
        expect(WebMock).to have_requested(:get, npm_url).once
      end
    end

    context "when the npm link resolves to a redirect" do
      let(:redirect_url) { "https://registry.npmjs.org/eTag" }
      let(:npm_latest_version_response) { nil }
      let(:npm_all_versions_response) { fixture("npm_responses", "etag.json") }

      before do
        stub_request(:get, npm_url)
          .to_return(status: 302, headers: { "Location" => redirect_url })
        stub_request(:get, redirect_url)
          .to_return(status: 200, body: npm_all_versions_response)
      end

      it { is_expected.to eq("https://github.com/jshttp/etag") }
    end

    context "when the npm link 404s" do
      before do
        stub_request(:get, npm_url).to_return(status: 404)
        stub_request(:get, npm_url + "/latest").to_return(status: 404)
        stub_request(:get, npm_url + "/latest").to_return(status: 404)
      end

      let(:npm_latest_version_response) { nil }
      let(:npm_all_versions_response) { fixture("npm_responses", "etag.json") }

      # Not an ideal error, but this should never happen
      specify { expect { finder.source_url }.to raise_error(JSON::ParserError) }
    end

    context "when dealing with a scoped package name" do
      before do
        stub_request(:get, "https://registry.npmjs.org/@etag%2Fetag/latest")
          .to_return(status: 200, body: npm_latest_version_response)
        stub_request(:get, "https://registry.npmjs.org/@etag%2Fetag")
          .to_return(status: 200, body: npm_all_versions_response)
      end

      let(:dependency_name) { "@etag/etag" }
      let(:npm_latest_version_response) { nil }
      let(:npm_all_versions_response) { fixture("npm_responses", "etag.json") }

      it "requests the escaped name" do
        finder.source_url

        expect(WebMock)
          .to have_requested(:get, "https://registry.npmjs.org/@etag%2Fetag")
      end

      context "when registry is private" do
        before do
          stub_request(:get, "https://registry.npmjs.org/@etag%2Fetag")
            .to_return(status: 404, body: '{"error":"Not found"}')
          stub_request(:get, "https://registry.npmjs.org/@etag%2Fetag")
            .with(headers: { "Authorization" => "Bearer secret_token" })
            .to_return(status: 200, body: npm_all_versions_response)
        end

        context "with credentials" do
          let(:credentials) do
            [
              Dependabot::Credential.new(
                {
                  "type" => "git_source",
                  "host" => "github.com",
                  "username" => "x-access-token",
                  "password" => "token"
                }
              ),
              Dependabot::Credential.new(
                {
                  "type" => "npm_registry",
                  "registry" => "registry.npmjs.org",
                  "token" => "secret_token"
                }
              )
            ]
          end

          it { is_expected.to eq("https://github.com/jshttp/etag") }
        end

        context "without credentials" do
          before do
            stub_request(:get, "https://registry.npmjs.org/@etag%2Fetag")
              .with(headers: { "Authorization" => "Bearer secret_token" })
              .to_return(status: 404)
          end

          it { is_expected.to be_nil }
        end
      end

      context "when dependency is hosted on gemfury" do
        before do
          body = fixture("gemfury_responses", "gemfury_response_etag.json")
          stub_request(:get, "https://npm.fury.io/dependabot/@etag%2Fetag")
            .to_return(status: 404, body: '{"error":"Not found"}')
          stub_request(
            :get, "https://npm.fury.io/dependabot/@etag%2Fetag/latest"
          ).to_return(status: 404, body: '{"error":"Not found"}')
          stub_request(
            :get, "https://npm.fury.io/dependabot/@etag%2Fetag/latest"
          ).to_return(status: 404, body: '{"error":"Not found"}')
          stub_request(:get, "https://npm.fury.io/dependabot/@etag%2Fetag")
            .with(headers: { "Authorization" => "Bearer secret_token" })
            .to_return(status: 200, body: body)
        end

        let(:dependency) do
          Dependabot::Dependency.new(
            name: dependency_name,
            version: "1.0",
            requirements: [{
              file: "package.json",
              requirement: "^1.0",
              groups: [],
              source: {
                type: "registry",
                url: "https://npm.fury.io/dependabot"
              }
            }],
            package_manager: "npm_and_yarn"
          )
        end

        context "with credentials" do
          let(:credentials) do
            [
              Dependabot::Credential.new(
                {
                  "type" => "git_source",
                  "host" => "github.com",
                  "username" => "x-access-token",
                  "password" => "token"
                }
              ),
              Dependabot::Credential.new(
                {
                  "type" => "npm_registry",
                  "registry" => "npm.fury.io/dependabot",
                  "token" => "secret_token"
                }
              )
            ]
          end

          it { is_expected.to eq("https://github.com/jshttp/etag") }
        end

        context "without credentials" do
          before do
            stub_request(
              :get, "https://registry.npmjs.org/@etag%2Fetag/latest"
            ).with(headers: { "Authorization" => "Bearer secret_token" })
              .to_return(status: 404)
            stub_request(
              :get, "https://registry.npmjs.org/@etag%2Fetag/latest"
            ).with(headers: { "Authorization" => "Bearer secret_token" })
              .to_return(status: 404)
            stub_request(:get, "https://registry.npmjs.org/@etag%2Fetag")
              .with(headers: { "Authorization" => "Bearer secret_token" })
              .to_return(status: 404)
          end

          it { is_expected.to be_nil }
        end
      end
    end

    context "when multiple sources are detected" do
      let(:npm_latest_version_response) { nil }
      let(:npm_all_versions_response) { nil }
      let(:dependency_name) { "@etag/etag" }

      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "git_source",
              "host" => "github.com",
              "username" => "x-access-token",
              "password" => "token"
            }
          ),
          Dependabot::Credential.new(
            {
              "type" => "npm_registry",
              "registry" => "npm.fury.io/dependabot",
              "token" => "secret_token"
            }
          )
        ]
      end

      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.0",
          requirements: [
            {
              file: "package.json",
              requirement: "^1.0",
              groups: [],
              source: {
                type: "registry",
                url: "https://registry.npmjs.org"
              }
            },
            {
              file: "package.json",
              requirement: "^1.0",
              groups: [],
              source: {
                type: "registry",
                url: "https://npm.fury.io/dependabot"
              }
            }
          ],
          package_manager: "npm_and_yarn"
        )
      end

      before do
        stub_request(
          :get, "https://npm.fury.io/dependabot/@etag%2Fetag/latest"
        ).to_return(status: 404, body: '{"error":"Not found"}').times(2)

        stub_request(:get, "https://npm.fury.io/dependabot/@etag%2Fetag")
          .with(headers: { "Authorization" => "Bearer secret_token" })
          .to_return(
            status: 200,
            body: fixture("gemfury_responses", "gemfury_response_etag.json")
          )
      end

      it "prefers to fetch metadata from the private registry" do
        expect(source_url).to eq("https://github.com/jshttp/etag")
      end
    end

    context "when there is a space in the package resolved URL" do
      let(:npm_latest_version_response) { nil }
      let(:npm_all_versions_response) { nil }
      let(:dependency_name) { "@etag/etag" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.0",
          requirements: [
            {
              file: "package.json",
              requirement: "^1.0",
              groups: [],
              source: {
                type: "registry",
                url: "https://npm.example.com/registry with spaces"
              }
            }
          ],
          package_manager: "npm_and_yarn"
        )
      end

      before do
        # the URL reported above has spaces, but we only stub the escaped versions
        stub_request(
          :get, "https://npm.example.com/registry%20with%20spaces/@etag%2Fetag/latest"
        ).to_return(status: 404, body: '{"error":"Not found"}').times(2)

        stub_request(:get, "https://npm.example.com/registry%20with%20spaces/@etag%2Fetag")
          .to_return(
            status: 200,
            body: fixture("gemfury_responses", "gemfury_response_etag.json")
          )
      end

      it "escapes the spaces before querying the content" do
        expect(source_url).to eq("https://github.com/jshttp/etag")
      end
    end

    context "when the latest listing is unavailable and the all-versions fallback repeats a dead homepage" do
      let(:npm_latest_version_response) { nil }
      let(:npm_all_versions_response) do
        JSON.dump(
          {
            "versions" => {
              "2.0.0" => {
                "homepage" => "https://typescript-eslint.io/typescript-eslint/typescript-eslint",
                "bugs" => { "url" => "https://typescript-eslint.io/typescript-eslint/issues" }
              },
              "1.0.0" => {
                "homepage" => "https://typescript-eslint.io/typescript-eslint/typescript-eslint",
                "bugs" => { "url" => "https://typescript-eslint.io/typescript-eslint/issues" }
              }
            }
          }
        )
      end

      before do
        stub_request(:get, npm_url + "/latest")
          .to_return(status: 404, body: '{"error":"Not found"}')
        stub_request(:get, "https://typescript-eslint.io/status").to_return(status: 404)
      end

      it "probes the repeated homepage host at most once" do
        expect(source_url).to be_nil
        expect(WebMock).to have_requested(:get, "https://typescript-eslint.io/status").once
      end
    end

    context "when the latest listing is unavailable but the first all-versions repository resolves" do
      let(:npm_latest_version_response) { nil }
      let(:npm_all_versions_response) do
        JSON.dump(
          {
            "versions" => {
              "2.0.0" => {
                "repository" => { "url" => "typescript-eslint/typescript-eslint" },
                "homepage" => "https://typescript-eslint.io/typescript-eslint/typescript-eslint"
              },
              "1.0.0" => {
                "homepage" => "https://typescript-eslint.io/typescript-eslint/typescript-eslint"
              }
            }
          }
        )
      end

      before do
        stub_request(:get, npm_url + "/latest")
          .to_return(status: 404, body: '{"error":"Not found"}')
        stub_request(:get, "https://typescript-eslint.io/status").to_return(status: 404)
      end

      it "returns the repository source without probing the homepage" do
        expect(source_url).to eq("https://github.com/typescript-eslint/typescript-eslint")
        expect(WebMock).not_to have_requested(:get, "https://typescript-eslint.io/status")
      end
    end
  end

  describe "#homepage_url" do
    subject(:homepage_url) { finder.homepage_url }

    let(:npm_url) { "https://registry.npmjs.org/etag" }

    before do
      stub_request(:get, npm_url + "/latest")
        .to_return(status: 200, body: npm_latest_version_response)
      stub_request(:get, npm_url)
        .to_return(status: 200, body: npm_all_versions_response)
    end

    context "when there is a homepage link in the npm response" do
      let(:npm_all_versions_response) do
        fixture("npm_responses", "npm_response_no_source.json")
      end
      let(:npm_latest_version_response) { nil }

      it "returns the specified homepage" do
        expect(homepage_url).to eq("https://example.come/jshttp/etag")
      end
    end
  end

  describe "#maintainer_changes" do
    subject(:maintainer_changes) { finder.maintainer_changes }

    let(:npm_url) { "https://registry.npmjs.org/etag" }
    let(:npm_all_versions_response) do
      fixture("npm_responses", "etag.json")
    end

    before do
      stub_request(:get, npm_url)
        .to_return(status: 200, body: npm_all_versions_response)
    end

    context "when the user that pushed this version has pushed before" do
      it { is_expected.to be_nil }
    end

    context "when the user that pushed this version hasn't pushed before" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.6.0",
          previous_version: "1.0.0",
          requirements: [{
            file: "package.json",
            requirement: "^1.0",
            groups: [],
            source: nil
          }],
          package_manager: "npm_and_yarn"
        )
      end

      it "gives details of the new releaser" do
        expect(maintainer_changes).to eq(
          "This version was pushed to npm by " \
          "[dougwilson](https://www.npmjs.com/~dougwilson), a new releaser " \
          "for etag since your current version."
        )
      end
    end

    context "when the maintainer name contains spaces" do
      let(:dependency_name) { "npm-package-json-lint" }
      let(:npm_url) { "https://registry.npmjs.org/npm-package-json-lint" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "10.0.0",
          previous_version: "9.0.0",
          requirements: [{
            file: "package.json",
            requirement: "^10.0",
            groups: [],
            source: nil
          }],
          package_manager: "npm_and_yarn"
        )
      end
      let(:npm_all_versions_response) do
        fixture("npm_responses", "npm-package-json-lint.json")
      end

      it "properly URL-encodes the maintainer name in the link" do
        expect(maintainer_changes).to eq(
          "This version was pushed to npm by " \
          "[GitHub Actions](https://www.npmjs.com/~GitHub%20Actions), a new releaser " \
          "for npm-package-json-lint since your current version."
        )
      end
    end
  end

  describe "#install_script_changes" do
    subject(:install_script_changes) { finder.install_script_changes }

    let(:dependency_name) { "install-scripts-pkg" }
    let(:npm_url) { "https://registry.npmjs.org/install-scripts-pkg" }
    let(:npm_all_versions_response) do
      fixture("npm_responses", "install_scripts.json")
    end

    before do
      stub_request(:get, npm_url)
        .to_return(status: 200, body: npm_all_versions_response)
    end

    context "when there is no previous version" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.1.0",
          requirements: [{
            file: "package.json",
            requirement: "^1.0",
            groups: [],
            source: nil
          }],
          package_manager: "npm_and_yarn"
        )
      end

      it { is_expected.to be_nil }
    end

    context "when a preinstall script is added alongside existing postinstall" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.3.0",
          previous_version: "1.2.0",
          requirements: [{
            file: "package.json",
            requirement: "^1.0",
            groups: [],
            source: nil
          }],
          package_manager: "npm_and_yarn"
        )
      end

      it "returns a notification about the added script" do
        expect(install_script_changes).to eq(
          "This version adds `preinstall` script that runs during installation. " \
          "Review the package contents before updating."
        )
      end
    end

    context "when a postinstall script is added" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.1.0",
          previous_version: "1.0.0",
          requirements: [{
            file: "package.json",
            requirement: "^1.0",
            groups: [],
            source: nil
          }],
          package_manager: "npm_and_yarn"
        )
      end

      it "returns a notification about the added script" do
        expect(install_script_changes).to eq(
          "This version adds `postinstall` script that runs during installation. " \
          "Review the package contents before updating."
        )
      end
    end

    context "when a postinstall script is modified" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.2.0",
          previous_version: "1.1.0",
          requirements: [{
            file: "package.json",
            requirement: "^1.0",
            groups: [],
            source: nil
          }],
          package_manager: "npm_and_yarn"
        )
      end

      it "returns a notification about the modified script" do
        expect(install_script_changes).to eq(
          "This version modifies `postinstall` script that runs during installation. " \
          "Review the package contents before updating."
        )
      end
    end

    context "when only non-install scripts change" do
      let(:npm_all_versions_response) do
        fixture("npm_responses", "etag.json")
      end
      let(:dependency_name) { "etag" }
      let(:npm_url) { "https://registry.npmjs.org/etag" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.7.0",
          previous_version: "1.6.0",
          requirements: [{
            file: "package.json",
            requirement: "^1.0",
            groups: [],
            source: nil
          }],
          package_manager: "npm_and_yarn"
        )
      end

      it { is_expected.to be_nil }
    end
  end

  describe "#attestation_changes" do
    subject(:attestation_changes) { finder.attestation_changes }

    let(:dependency_name) { "attestation-pkg" }
    let(:npm_url) { "https://registry.npmjs.org/attestation-pkg" }
    let(:npm_all_versions_response) do
      fixture("npm_responses", "attestation_changes.json")
    end

    before do
      stub_request(:get, npm_url)
        .to_return(status: 200, body: npm_all_versions_response)
    end

    context "when there is no previous version" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.1.0",
          requirements: [{
            file: "package.json",
            requirement: "^1.0",
            groups: [],
            source: nil
          }],
          package_manager: "npm_and_yarn"
        )
      end

      it { is_expected.to be_nil }
    end

    context "when attestation is lost between versions" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.2.0",
          previous_version: "1.1.0",
          requirements: [{
            file: "package.json",
            requirement: "^1.0",
            groups: [],
            source: nil
          }],
          package_manager: "npm_and_yarn"
        )
      end

      it "returns a warning about lost attestation" do
        expect(attestation_changes).to eq(
          "This version has no provenance attestation, while the previous version " \
          "(1.1.0) was attested. Review the " \
          "[package versions](https://www.npmjs.com/package/attestation-pkg?activeTab=versions) " \
          "before updating."
        )
      end
    end

    context "when both versions are attested" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.3.0",
          previous_version: "1.1.0",
          requirements: [{
            file: "package.json",
            requirement: "^1.0",
            groups: [],
            source: nil
          }],
          package_manager: "npm_and_yarn"
        )
      end

      it { is_expected.to be_nil }
    end

    context "when neither version is attested" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.2.0",
          previous_version: "1.0.0",
          requirements: [{
            file: "package.json",
            requirement: "^1.0",
            groups: [],
            source: nil
          }],
          package_manager: "npm_and_yarn"
        )
      end

      it { is_expected.to be_nil }
    end

    context "when attestation is gained" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.1.0",
          previous_version: "1.0.0",
          requirements: [{
            file: "package.json",
            requirement: "^1.0",
            groups: [],
            source: nil
          }],
          package_manager: "npm_and_yarn"
        )
      end

      it { is_expected.to be_nil }
    end

    context "when using a non-standard registry" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.2.0",
          previous_version: "1.1.0",
          requirements: [{
            file: "package.json",
            requirement: "^1.0",
            groups: [],
            source: { type: "registry", url: "https://npm.pkg.github.com" }
          }],
          package_manager: "npm_and_yarn"
        )
      end

      before do
        stub_request(:get, "https://npm.pkg.github.com/attestation-pkg")
          .to_return(status: 200, body: npm_all_versions_response)
      end

      it { is_expected.to be_nil }
    end
  end

  describe "#dependency_url" do
    subject(:dependency_url) { finder.send(:dependency_url) }

    context "when no source information is available" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.6.0",
          requirements: [
            { file: "package.json", requirement: "^1.0", groups: [], source: nil }
          ],
          package_manager: "npm_and_yarn"
        )
      end

      context "without credentials" do
        let(:credentials) { [] }

        it "falls back to public npm registry" do
          expect(dependency_url).to eq("https://registry.npmjs.org/etag")
        end
      end

      context "with replaces-base credential" do
        let(:credentials) do
          [Dependabot::Credential.new(
            {
              "type" => "npm_registry",
              "registry" => "jfrogghdemo.jfrog.io/artifactory/api/npm/e2e-tests-dependabot-npm/",
              "token" => "secret_token",
              "replaces-base" => true
            }
          )]
        end

        it "uses private registry from credentials" do
          expect(dependency_url).to eq("https://jfrogghdemo.jfrog.io/artifactory/api/npm/e2e-tests-dependabot-npm/etag")
        end

        it "removes trailing slashes from registry URL" do
          expect(dependency_url).not_to include("npm//etag")
        end
      end

      context "with registry URL that has no protocol" do
        let(:credentials) do
          [Dependabot::Credential.new(
            {
              "type" => "npm_registry",
              "registry" => "npm.fury.io/dependabot",
              "token" => "secret_token",
              "replaces-base" => true
            }
          )]
        end

        it "adds https protocol" do
          expect(dependency_url).to eq("https://npm.fury.io/dependabot/etag")
        end
      end

      context "with multiple credentials" do
        let(:credentials) do
          [
            Dependabot::Credential.new(
              {
                "type" => "npm_registry",
                "registry" => "https://npm.fury.io/dependabot",
                "token" => "secret_token",
                "replaces-base" => true
              }
            ),
            Dependabot::Credential.new(
              {
                "type" => "npm_registry",
                "registry" => "another.registry.com",
                "token" => "another_secret_token"
              }
            )
          ]
        end

        it "takes precedence over other credentials" do
          expect(dependency_url).to eq("https://npm.fury.io/dependabot/etag")
        end
      end

      context "with scoped dependency name" do
        let(:dependency_name) { "@babel/core" }
        let(:credentials) do
          [Dependabot::Credential.new(
            {
              "type" => "npm_registry",
              "registry" => "npm.fury.io/dependabot",
              "token" => "secret_token",
              "replaces-base" => true
            }
          )]
        end

        it "escapes dependency name properly" do
          expect(dependency_url).to eq("https://npm.fury.io/dependabot/@babel%2Fcore")
        end
      end
    end

    context "when source information is available from lockfile" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: dependency_name,
          version: "1.6.0",
          requirements: [
            {
              file: "package.json",
              requirement: "^1.0",
              groups: [],
              source: { type: "registry", url: "https://npm.fury.io/dependabot" }
            }
          ],
          package_manager: "npm_and_yarn"
        )
      end

      let(:credentials) do
        [Dependabot::Credential.new(
          {
            "type" => "npm_registry",
            "registry" => "different.registry.com",
            "token" => "secret_token",
            "replaces-base" => true
          }
        )]
      end

      it "uses replaces-base credentials, not source from lockfile" do
        expect(dependency_url).to eq("https://different.registry.com/etag")
      end
    end
  end

  context "when the npm registry names a GitHub repository" do
    let(:dependency) do
      Dependabot::Dependency.new(
        name: dependency_name,
        version: "2.0.0",
        previous_version: "1.0.0",
        requirements: [
          { file: "package.json", requirement: "^2.0", groups: [], source: requirement_source }
        ],
        previous_requirements: [
          { file: "package.json", requirement: "^1.0", groups: [], source: requirement_source }
        ],
        package_manager: "npm_and_yarn"
      )
    end
    let(:requirement_source) { nil }
    let(:registry_repository_url) { "https://github.com/example-org/example-package" }
    let(:repo_api_url) { "https://api.github.com/repos/example-org/example-package" }
    let(:repository_is_private) { true }
    let(:upgrade_guide_api_url) { "#{repo_api_url}/contents/UPGRADE.md?ref=main" }

    before do
      stub_request(:get, "https://registry.npmjs.org/etag/latest").to_return(
        status: 200,
        body: {
          name: "etag",
          version: "2.0.0",
          repository: { type: "git", url: registry_repository_url }
        }.to_json
      )
      stub_request(:get, repo_api_url).to_return(
        status: 200,
        body: { full_name: "example-org/example-package", private: repository_is_private }.to_json,
        headers: { "Content-Type" => "application/json" }
      )
      stub_request(:get, "#{repo_api_url}/contents/").to_return(
        status: 200,
        body: [{
          name: "UPGRADE.md",
          path: "UPGRADE.md",
          type: "file",
          size: 30,
          url: upgrade_guide_api_url,
          html_url: "https://github.com/example-org/example-package/blob/main/UPGRADE.md",
          download_url: "https://raw.githubusercontent.com/example-org/example-package/main/UPGRADE.md"
        }].to_json,
        headers: { "Content-Type" => "application/json" }
      )
      stub_request(:get, upgrade_guide_api_url).to_return(
        status: 200,
        body: { content: Base64.encode64("UPGRADE-GUIDE-MARKER") }.to_json,
        headers: { "Content-Type" => "application/json" }
      )
    end

    context "when the repository is private" do
      it "doesn't read content from the repository" do
        expect(finder.source_url).to eq("https://github.com/example-org/example-package")
        expect(finder.upgrade_guide_text).to be_nil
        expect(finder.changelog_text).to be_nil
        expect(finder.releases_text).to be_nil
        expect(finder.commits).to eq([])
        expect(WebMock).not_to have_requested(:get, %r{\A#{Regexp.escape(repo_api_url)}/})
      end
    end

    context "when the repository is public" do
      let(:repository_is_private) { false }

      it "reads the upgrade guide" do
        expect(finder.upgrade_guide_text).to eq("UPGRADE-GUIDE-MARKER")
      end
    end

    context "when the repository's visibility can't be determined" do
      before { stub_request(:get, repo_api_url).to_return(status: 404) }

      it "doesn't read the upgrade guide" do
        expect(finder.upgrade_guide_text).to be_nil
        expect(WebMock).not_to have_requested(:get, "#{repo_api_url}/contents/")
      end
    end

    context "when the repository response isn't valid JSON" do
      subject(:metadata) do
        Dependabot::PullRequestCreator::MessageBuilder::MetadataPresenter.new(
          dependency: dependency,
          source: Dependabot::Source.new(provider: "github", repo: "example-org/app"),
          metadata_finder: finder,
          vulnerabilities_fixed: [{
            "title" => "VULNERABILITY-TITLE-MARKER",
            "description" => "VULNERABILITY-DESCRIPTION-MARKER",
            "patched_versions" => ["2.0.0"],
            "unaffected_versions" => [],
            "affected_versions" => ["< 2.0.0"]
          }],
          github_redirection_service: "redirect.github.com"
        ).to_s
      end

      before do
        stub_request(:get, repo_api_url).to_return(
          status: 200,
          body: "{not json",
          headers: { "Content-Type" => "application/json" }
        )
        stub_request(:get, "https://registry.npmjs.org/etag").to_return(
          status: 200,
          body: {
            name: "etag",
            time: { "1.0.0" => "2024-01-01T00:00:00.000Z", "2.0.0" => "2024-02-01T00:00:00.000Z" },
            versions: {
              "1.0.0" => { _npmUser: { name: "first-releaser" }, dist: { attestations: {} } },
              "2.0.0" => { _npmUser: { name: "new-releaser" }, dist: {} }
            }
          }.to_json
        )
      end

      it "keeps the rest of the metadata" do
        expect(metadata).to include("VULNERABILITY-DESCRIPTION-MARKER")
          .and include("Maintainer changes")
          .and include("new-releaser")
          .and include("Attestation changes")
        expect(metadata).not_to include("UPGRADE-GUIDE-MARKER")
        expect(WebMock).not_to have_requested(:get, %r{\A#{Regexp.escape(repo_api_url)}/})
      end
    end

    context "when the dependency has an explicit registry source" do
      let(:requirement_source) { { type: "registry", url: "https://registry.npmjs.org" } }

      it "doesn't read the upgrade guide" do
        expect(finder.upgrade_guide_text).to be_nil
        expect(WebMock).not_to have_requested(:get, "#{repo_api_url}/contents/")
      end
    end

    context "when the dependency has a git source in the manifest" do
      let(:requirement_source) do
        {
          type: "git",
          url: "https://github.com/example-org/example-package",
          branch: nil,
          ref: "main"
        }
      end

      it "reads the upgrade guide without checking visibility" do
        expect(finder.upgrade_guide_text).to eq("UPGRADE-GUIDE-MARKER")
        expect(WebMock).not_to have_requested(:get, repo_api_url)
      end
    end

    context "when the registry names a repository outside github.com" do
      let(:registry_repository_url) { "https://gitlab.com/example-org/example-package" }

      it "doesn't read content from the repository" do
        expect(finder.source_url).to eq(registry_repository_url)
        expect(finder.upgrade_guide_text).to be_nil
        expect(finder.releases_text).to be_nil
        expect(WebMock).not_to have_requested(:any, /gitlab\.com/)
      end
    end

    context "when the registry's directory leaves the repository" do
      let(:repository_is_private) { false }

      before do
        stub_request(:get, "https://registry.npmjs.org/etag/latest").to_return(
          status: 200,
          body: {
            name: "etag",
            version: "2.0.0",
            repository: {
              type: "git",
              url: registry_repository_url,
              directory: "../../../other-org/other-repo/contents"
            }
          }.to_json
        )
      end

      it "doesn't read content from the repository" do
        expect(finder.upgrade_guide_text).to be_nil
        expect(WebMock).not_to have_requested(:get, %r{\Ahttps://api\.github\.com/repos/})
      end
    end
  end
end
