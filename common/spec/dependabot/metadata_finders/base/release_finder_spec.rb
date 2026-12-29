# typed: false
# frozen_string_literal: true

require "octokit"
require "gitlab"
require "spec_helper"
require "dependabot/dependency"
require "dependabot/source"
require "dependabot/metadata_finders/base/release_finder"

RSpec.describe Dependabot::MetadataFinders::Base::ReleaseFinder do
  subject(:finder) do
    described_class.new(
      source: source,
      dependency: dependency,
      credentials: credentials
    )
  end

  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: dependency_version,
      requirements: requirements,
      previous_requirements: previous_requirements,
      previous_version: dependency_previous_version,
      package_manager: "dummy"
    )
  end
  let(:requirements) do
    [{ file: "Gemfile", requirement: ">= 0", groups: [], source: nil }]
  end
  let(:previous_requirements) do
    [{ file: "Gemfile", requirement: ">= 0", groups: [], source: nil }]
  end
  let(:dependency_name) { "business" }
  let(:dependency_version) { "1.4.0" }
  let(:dependency_previous_version) { "1.0.0" }
  let(:credentials) { github_credentials }
  let(:source) do
    Dependabot::Source.new(
      provider: "github",
      repo: "gocardless/#{dependency_name}"
    )
  end

  describe "#releases_url" do
    subject(:releases_url) { finder.releases_url }

    context "with a github repo" do
      let(:github_url) do
        "https://api.github.com/repos/gocardless/#{dependency_name}/" \
          "releases?per_page=100"
      end

      let(:github_response) { fixture("github", "business_releases.json") }

      before do
        stub_request(:get, github_url)
          .to_return(status: 200,
                     body: github_response,
                     headers: { "Content-Type" => "application/json" })
      end

      it "gets the right URL" do
        expect(releases_url).to eq("https://github.com/gocardless/business/releases")
      end
    end

    context "with a gitlab source" do
      let(:gitlab_url) do
        "https://gitlab.com/api/v4/projects/org%2Fbusiness/repository/tags"
      end
      let(:source) do
        Dependabot::Source.new(
          provider: "gitlab",
          repo: "org/#{dependency_name}"
        )
      end

      let(:gitlab_response) { fixture("gitlab", "business_tags.json") }

      before do
        stub_request(:get, gitlab_url)
          .to_return(status: 200,
                     body: gitlab_response,
                     headers: { "Content-Type" => "application/json" })
      end

      it "gets the right URL" do
        expect(releases_url).to eq("https://gitlab.com/org/business/tags")
      end
    end

    context "without a source" do
      let(:source) { nil }

      it { is_expected.to be_nil }
    end

    context "with an azure source" do
      let(:source) do
        Dependabot::Source
          .from_url("https://dev.azure.com/saigkill/_git/hoe-manns")
      end

      it "gets the right URL" do
        expect(releases_url)
          .to eq("https://dev.azure.com/saigkill/_git/hoe-manns/tags")
      end
    end

    context "with a codecommit source" do
      let(:source) do
        Dependabot::Source.new(
          provider: "codecommit",
          repo: "repos/#{dependency_name}"
        )
      end

      it { is_expected.to be_nil }
    end
  end

  describe "#releases_text" do
    subject(:releases_text) { finder.releases_text }

    context "with a github repo" do
      let(:github_url) do
        "https://api.github.com/repos/gocardless/#{dependency_name}/" \
          "releases?per_page=100"
      end

      let(:github_status) { 200 }

      before do
        stub_request(:get, github_url)
          .to_return(status: github_status,
                     body: github_response,
                     headers: { "Content-Type" => "application/json" })
      end

      context "with releases" do
        let(:github_response) { fixture("github", "business_releases.json") }

        context "when the release is present" do
          let(:dependency_version) { "1.8.0" }

          context "when updating from one version previous" do
            let(:dependency_previous_version) { "1.7.0" }

            it "gets the right text" do
              expect(releases_text)
                .to eq(
                  "## v1.8.0\n" \
                  "- Add 2018-2027 TARGET holiday defintions\n" \
                  "- Add 2018-2027 Bankgirot holiday defintions"
                )
            end

            it "caches the call to GitHub" do
              finder.releases_text
              finder.releases_text
              expect(WebMock).to have_requested(:get, github_url).once
            end

            context "when the release is a draft" do
              let(:github_response) do
                releases = JSON.parse(fixture("github", "business_releases.json"))
                releases.each { |r| r["draft"] = true if r["tag_name"] == "v1.8.0" }
                releases.to_json
              end

              it "doesn't include it" do
                expect(releases_text.to_s).not_to include("TARGET holiday")
              end
            end

            context "with git tags" do
              let(:dependency) do
                Dependabot::Dependency.new(
                  name: dependency_name,
                  version: "a" * 40,
                  requirements: [{
                    file: "Gemfile",
                    requirement: nil,
                    groups: [],
                    source: {
                      type: "git",
                      url: "https://github.com/actions/setup-node",
                      ref: "v1.8.0",
                      branch: nil
                    }
                  }],
                  previous_requirements: [{
                    file: "Gemfile",
                    requirement: nil,
                    groups: [],
                    source: {
                      type: "git",
                      url: "https://github.com/actions/setup-node",
                      ref: "v1.7.0",
                      branch: nil
                    }
                  }],
                  previous_version: nil,
                  package_manager: "dummy"
                )
              end

              it "gets the right text" do
                expect(releases_text)
                  .to eq(
                    "## v1.8.0\n" \
                    "- Add 2018-2027 TARGET holiday defintions\n" \
                    "- Add 2018-2027 Bankgirot holiday defintions"
                  )
              end
            end

            context "when the release is prefixed" do
              let(:github_response) do
                fixture("github", "prefixed_releases.json")
              end

              it "still gets the right text" do
                expect(releases_text)
                  .to eq(
                    "## business-1.8.0\n" \
                    "- Add 2018-2027 TARGET holiday defintions\n" \
                    "- Add 2018-2027 Bankgirot holiday defintions"
                  )
              end
            end

            context "when the release name contains another dotted version" do
              let(:github_response) do
                releases = JSON.parse(fixture("github", "business_releases.json"))
                releases.find { |release| release.fetch("tag_name") == "v1.8.0" }
                        .store("name", "v1.8.0 - bump to Ruby 3.3")
                releases.to_json
              end

              it "uses the release matched by the updated version" do
                expect(releases_text)
                  .to eq(
                    "## v1.8.0 - bump to Ruby 3.3\n" \
                    "- Add 2018-2027 TARGET holiday defintions\n" \
                    "- Add 2018-2027 Bankgirot holiday defintions"
                  )
              end
            end

            context "when the release name looks like a different version" do
              let(:github_response) do
                releases = JSON.parse(fixture("github", "business_releases.json"))
                releases.find { |release| release.fetch("tag_name") == "v1.8.0" }
                        .store("name", "v1.8.0.1")
                releases.to_json
              end

              it "uses the release matched by the updated version" do
                expect(releases_text)
                  .to eq(
                    "## v1.8.0.1\n" \
                    "- Add 2018-2027 TARGET holiday defintions\n" \
                    "- Add 2018-2027 Bankgirot holiday defintions"
                  )
              end
            end

            context "when the release is blank" do
              let(:dependency_version) { "1.7.0" }
              let(:dependency_previous_version) { "1.7.0.beta" }

              it { is_expected.to be_nil }
            end

            context "when the release is nil" do
              let(:dependency_version) { "1.7.0.beta" }
              let(:dependency_previous_version) { "1.7.0.alpha" }

              it { is_expected.to be_nil }
            end

            context "when there are blank names" do
              let(:github_response) do
                fixture("github", "releases_no_names.json")
              end

              it "falls back to the tag name" do
                expect(releases_text)
                  .to eq(
                    "## v1.8.0\n" \
                    "- Add 2018-2027 TARGET holiday defintions\n" \
                    "- Add 2018-2027 Bankgirot holiday defintions"
                  )
              end
            end

            context "with a numeric prefix (rare)" do
              let(:github_response) do
                fixture("github", "releases_number_prefix.json")
              end

              it { is_expected.to be_nil }
            end

            context "when tag names have dashes and it's Java" do
              let(:github_response) do
                fixture("github", "releases_dash_tags.json")
              end
              let(:dependency_version) { "6.5.1" }
              let(:dependency_previous_version) { "6.4.0" }

              it "falls back to the tag name" do
                expect(releases_text)
                  .to eq(
                    "## JasperReports 6.5.1\n" \
                    "Body for 6.5.1\n" \
                    "\n" \
                    "## JasperReports 6.5.0\n" \
                    "Body for 6.5.0\n" \
                    "\n" \
                    "## JasperReports 6.4.3\n" \
                    "Body for 6.4.3\n" \
                    "\n" \
                    "## JasperReports 6.4.1\n" \
                    "Body for 6.4.1"
                  )
              end
            end
          end

          context "when updating from several versions previous" do
            let(:dependency_previous_version) { "1.6.0" }

            it "gets the right text" do
              expect(releases_text)
                .to eq(
                  "## v1.8.0\n" \
                  "- Add 2018-2027 TARGET holiday defintions\n" \
                  "- Add 2018-2027 Bankgirot holiday defintions\n" \
                  "\n" \
                  "## v1.7.0\n" \
                  "No release notes provided.\n" \
                  "\n" \
                  "## v1.7.0.beta\n" \
                  "No release notes provided.\n" \
                  "\n" \
                  "## v1.7.0.alpha\n" \
                  "No release notes provided."
                )
            end

            context "when an intermediate release name contains another dotted version" do
              let(:dependency_previous_version) { "1.5.0" }
              let(:github_response) do
                releases = JSON.parse(fixture("github", "business_releases.json"))
                releases.find { |release| release.fetch("tag_name") == "v1.6.0" }
                        .store("name", "v1.6.0 - supports Ruby 3.3")
                releases.to_json
              end

              it "uses the valid release tag when filtering" do
                expect(releases_text).to include(
                  "## v1.6.0 - supports Ruby 3.3",
                  "Mad props to @greysteil and "
                )
              end
            end

            context "when all versions are blank or nil" do
              let(:dependency_version) { "1.7.0" }

              it { is_expected.to be_nil }
            end

            context "when the latest version is blank, but not all are" do
              let(:dependency_version) { "1.7.0" }
              let(:dependency_previous_version) { "1.5.0" }

              it "gets the right text" do
                expect(releases_text)
                  .to eq(
                    "## v1.7.0\n" \
                    "No release notes provided.\n" \
                    "\n" \
                    "## v1.7.0.beta\n" \
                    "No release notes provided.\n" \
                    "\n" \
                    "## v1.7.0.alpha\n" \
                    "No release notes provided.\n" \
                    "\n" \
                    "## v1.6.0\n" \
                    "Mad props to @greysteil and " \
                    "[@hmarr](https://github.com/hmarr) for the " \
                    "@angular/scope work - " \
                    "see [changelog](CHANGELOG.md)."
                  )
              end
            end
          end

          context "when the previous release doesn't have a github release" do
            let(:dependency_previous_version) { "1.5.1" }

            it "uses the version number to filter the releases" do
              expect(releases_text)
                .to eq(
                  "## v1.8.0\n" \
                  "- Add 2018-2027 TARGET holiday defintions\n" \
                  "- Add 2018-2027 Bankgirot holiday defintions\n" \
                  "\n" \
                  "## v1.7.0\n" \
                  "No release notes provided.\n" \
                  "\n" \
                  "## v1.7.0.beta\n" \
                  "No release notes provided.\n" \
                  "\n" \
                  "## v1.7.0.alpha\n" \
                  "No release notes provided.\n" \
                  "\n" \
                  "## v1.6.0\n" \
                  "Mad props to @greysteil and " \
                  "[@hmarr](https://github.com/hmarr) for the " \
                  "@angular/scope work - " \
                  "see [changelog](CHANGELOG.md)."
                )
            end
          end

          describe "updating from no previous release to new release", :vcr do
            let(:dependency_name) { "actions/checkout" }
            let(:dependency_version) do
              "aabbfeb2ce60b5bd82389903509092c4648a9713"
            end
            let(:dependency_previous_version) { nil }
            let(:requirements) do
              [{
                requirement: nil,
                groups: [],
                file: ".github/workflows/workflow.yml",
                metadata: { declaration_string: "actions/checkout@v2.1.0" },
                source: {
                  type: "git",
                  url: "https://github.com/actions/checkout",
                  ref: "v2.2.0",
                  branch: nil
                }
              }, {
                requirement: nil,
                groups: [],
                file: ".github/workflows/workflow.yml",
                metadata: { declaration_string: "actions/checkout@master" },
                source: {
                  type: "git",
                  url: "https://github.com/actions/checkout",
                  ref: "v2.2.0",
                  branch: nil
                }
              }]
            end
            let(:previous_requirements) do
              [{
                requirement: nil,
                groups: [],
                file: ".github/workflows/workflow.yml",
                metadata: { declaration_string: "actions/checkout@v2.1.0" },
                source: {
                  type: "git",
                  url: "https://github.com/actions/checkout",
                  ref: "v2.1.0",
                  branch: nil
                }
              }, {
                requirement: nil,
                groups: [],
                file: ".github/workflows/workflow.yml",
                metadata: { declaration_string: "actions/checkout@master" },
                source: {
                  type: "git",
                  url: "https://github.com/actions/checkout",
                  ref: "master",
                  branch: nil
                }
              }]
            end
            let(:source) do
              Dependabot::Source.new(
                provider: "github",
                repo: dependency_name
              )
            end

            it { is_expected.to start_with("## v2.2.0") }
          end
        end

        context "when the release is not present" do
          let(:dependency_version) { "1.9.0" }
          let(:dependency_previous_version) { "1.8.0" }

          it { is_expected.to be_nil }

          context "when there is a blank named release that needs excluding" do
            let(:github_response) do
              fixture("github", "releases_ember_cp.json")
            end
            let(:dependency_version) { "3.5.3" }
            let(:dependency_previous_version) { "3.5.2" }

            it { is_expected.to be_nil }
          end

          context "when the release has 'Fix #123' names" do
            let(:dependency_version) { "2.1.0" }
            let(:dependency_previous_version) { "2.0.0" }
            let(:github_response) do
              fixture("github", "releases_fix_names.json")
            end

            it "figures out not to use the 'Fix #123' names" do
              expect(releases_text).to be_nil
            end
          end
        end

        context "when the release has a bad name" do
          let(:dependency_version) { "1.8.0" }
          let(:dependency_previous_version) { "1.7.0" }
          let(:github_response) do
            fixture("github", "business_releases_bad_name.json")
          end

          it "gets the right text" do
            expect(releases_text)
              .to eq(
                "## v1.7.0\n" \
                "- Add 2018-2027 TARGET holiday defintions\n" \
                "- Add 2018-2027 Bankgirot holiday defintions"
              )
          end
        end

        context "when the tags are for a monorepo" do
          let(:dependency_name) { "Flurl.Http" }
          let(:dependency_version) { "2.4.0" }
          let(:dependency_previous_version) { "2.3.2" }
          let(:github_response) { fixture("github", "releases_monorepo.json") }

          it "gets the right text" do
            expect(releases_text)
              .to eq(
                "## Flurl.Http 2.4.0\n" \
                "- Improved `ConnectionLeaseTimeout` implementation (#330)"
              )
          end
        end

        context "when there are tags containing the dependency name as a substring" do
          let(:dependency_name) { "React" }
          let(:dependency_version) { "18.3.1" }
          let(:dependency_previous_version) { "18.3.0" }
          let(:github_response) { fixture("github", "releases_with_mixed_tag_formats.json") }

          it "doesn't filter out the tag when there are unrelated tags containing the package name" do
            expect(releases_text)
              .to eq(
                "## 18.3.1 (April 26, 2024)\n" \
                "- Export `act` from `react` [f1338f](https://github.com/facebook/react/commit/f1338f8080abd1386454a10bbf93d67bfe37ce85)"
              )
          end
        end

        # Releases of CLDMV/slothlet: the main package is tagged v<version>, the other packages
        # <package>@<version>, and their names start with the main package's name.
        context "when other packages in the repo have names that start with the dependency name" do
          let(:dependency_name) { "@cldmv/slothlet" }
          let(:dependency_version) { "3.24.0" }
          let(:dependency_previous_version) { "3.23.0" }
          let(:source) { Dependabot::Source.new(provider: "github", repo: "CLDMV/slothlet") }
          let(:github_url) { "https://api.github.com/repos/CLDMV/slothlet/releases?per_page=100" }
          let(:github_response) { fixture("github", "releases_monorepo_package_name_prefix.json") }

          it "uses the dependency's own release" do
            expect(releases_text).to eq("## v3.24.0\n# Slothlet v3.24.0 Changelog")
          end

          context "when the API lists the releases in a different order" do
            let(:github_response) do
              JSON.generate(JSON.parse(fixture("github", "releases_monorepo_package_name_prefix.json")).reverse)
            end

            it "uses the same release" do
              expect(releases_text).to eq("## v3.24.0\n# Slothlet v3.24.0 Changelog")
            end
          end
        end

        context "when another package's name is the dependency's name and a number" do
          let(:dependency_name) { "@scope/foo" }
          let(:dependency_version) { "2.0.0" }
          let(:dependency_previous_version) { "1.9.0" }
          let(:source) { Dependabot::Source.new(provider: "github", repo: "scope/foo") }
          let(:github_url) { "https://api.github.com/repos/scope/foo/releases?per_page=100" }
          let(:github_response) do
            JSON.generate(
              [
                { id: 30, tag_name: "@scope/foo-2@2.0.0", name: "@scope/foo-2@2.0.0", body: "Notes for foo-2",
                  prerelease: false },
                { id: 20, tag_name: "v2.0.0", name: "v2.0.0", body: "Notes for v2.0.0", prerelease: false },
                { id: 10, tag_name: "v1.9.0", name: "v1.9.0", body: "Notes for v1.9.0", prerelease: false }
              ]
            )
          end

          it "uses the dependency's own release" do
            expect(releases_text).to eq("## v2.0.0\nNotes for v2.0.0")
          end
        end

        context "when the new version is only tagged as <prefix>@<version>" do
          let(:dependency_version) { "2.0.0" }
          let(:dependency_previous_version) { "1.0.0" }
          let(:github_response) do
            JSON.generate(
              [
                { id: 20, tag_name: "release@2.0.0", name: "release@2.0.0", body: "Notes for 2.0.0",
                  prerelease: false },
                { id: 10, tag_name: "v1.0.0", name: "v1.0.0", body: "Notes for 1.0.0", prerelease: false }
              ]
            )
          end

          it "uses that release" do
            expect(releases_text).to eq("## release@2.0.0\nNotes for 2.0.0")
          end
        end

        context "when two releases have the same version" do
          let(:dependency_version) { "2.0.0" }
          let(:dependency_previous_version) { "1.9.0" }
          let(:releases) do
            [
              { id: 20, tag_name: "v2.0.0", name: "v2.0.0", body: "Notes for v2.0.0", prerelease: false },
              { id: 10, tag_name: "2.0.0", name: "2.0.0", body: "Notes for 2.0.0", prerelease: false },
              { id: 5, tag_name: "v1.9.0", name: "v1.9.0", body: "Notes for v1.9.0", prerelease: false }
            ]
          end
          let(:github_response) { JSON.generate(releases) }

          it "orders them the same way whatever order the API lists them in" do
            texts = releases.permutation.map do |order|
              stub_request(:get, github_url)
                .to_return(status: 200, body: JSON.generate(order), headers: { "Content-Type" => "application/json" })
              described_class.new(source: source, dependency: dependency, credentials: credentials).releases_text
            end

            expect(texts.uniq).to eq(["## v2.0.0\nNotes for v2.0.0\n\n## 2.0.0\nNotes for 2.0.0"])
          end
        end

        context "without GitHub credentials" do
          let(:credentials) do
            [{
              "type" => "git_source",
              "host" => "bitbucket.org",
              "username" => "greysteil",
              "password" => "secret_token"
            }]
          end

          context "when authentication fails" do
            before { stub_request(:get, github_url).to_return(status: 404) }

            it { is_expected.to be_nil }
          end

          context "when authentication succeeds" do
            before do
              stub_request(:get, github_url)
                .to_return(status: github_status,
                           body: github_response,
                           headers: { "Content-Type" => "application/json" })
            end

            let(:github_response) do
              fixture("github", "business_releases.json")
            end

            let(:dependency_version) { "1.8.0" }
            let(:dependency_previous_version) { "1.7.0" }

            it "gets the right text" do
              expect(releases_text)
                .to eq(
                  "## v1.8.0\n" \
                  "- Add 2018-2027 TARGET holiday defintions\n" \
                  "- Add 2018-2027 Bankgirot holiday defintions"
                )
            end
          end
        end

        context "when the update has no version" do
          let(:dependency_version) { nil }
          let(:dependency_previous_version) { nil }

          it { is_expected.to be_nil }
        end
      end

      context "when access to the repo is blocked" do
        let(:github_response) { fixture("github", "dmca_takedown.json") }
        let(:github_status) { 451 }

        it { is_expected.to be_nil }
      end
    end

    context "with a gitlab source" do
      let(:gitlab_url) do
        "https://gitlab.com/api/v4/projects/org%2Fbusiness/repository/tags"
      end
      let(:dependency_version) { "1.4.0" }
      let(:dependency_previous_version) { "1.3.0" }
      let(:source) do
        Dependabot::Source.new(
          provider: "gitlab",
          repo: "org/#{dependency_name}"
        )
      end

      let(:gitlab_response) { fixture("gitlab", "business_tags.json") }

      before do
        stub_request(:get, gitlab_url)
          .to_return(status: 200,
                     body: gitlab_response,
                     headers: { "Content-Type" => "application/json" })
      end

      it "gets the right text" do
        expect(releases_text)
          .to eq(
            "## v1.4.0\n" \
            "Some release notes"
          )
      end

      context "with unordered and incomplete tag metadata" do
        let(:dependency_previous_version) { "1.2.0" }
        let(:gitlab_response) do
          [
            {
              name: "v1.3.0",
              commit: { authored_date: "2026-01-01T12:00:00Z" },
              release: { tag_name: "v1.3.0", description: "Notes for 1.3.0" }
            },
            {
              name: "v9.0.0",
              commit: { authored_date: "2026-01-03T12:00:00Z" }
            },
            {
              name: "v1.4.0",
              commit: { authored_date: "2026-01-02T12:00:00Z" },
              release: { tag_name: "v1.4.0", description: nil }
            }
          ].to_json
        end

        it "sorts releases and ignores tags without release metadata" do
          expect(releases_text)
            .to eq(
              "## v1.4.0\n" \
              "No release notes provided.\n\n" \
              "## v1.3.0\n" \
              "Notes for 1.3.0"
            )
        end
      end
    end

    context "with an azure source" do
      let(:source) do
        Dependabot::Source
          .from_url("https://dev.azure.com/saigkill/_git/hoe-manns")
      end

      it { is_expected.to be_nil }
    end

    context "without a recognised source" do
      let(:source) { nil }

      it { is_expected.to be_nil }
    end
  end
end
