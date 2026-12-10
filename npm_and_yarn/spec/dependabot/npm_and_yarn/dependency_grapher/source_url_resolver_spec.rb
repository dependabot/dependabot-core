# typed: false
# frozen_string_literal: true

require "spec_helper"
require "dependabot/npm_and_yarn/dependency_grapher/source_url_resolver"
require "dependabot/npm_and_yarn/package_manager"

RSpec.describe Dependabot::NpmAndYarn::DependencyGrapher::SourceUrlResolver do
  subject(:source_urls) do
    described_class.new(lockfile: lockfile, package_manager: package_manager).source_urls
  end

  context "with an npm v3 package-lock.json" do
    let(:package_manager) { Dependabot::NpmAndYarn::NpmPackageManager::NAME }
    let(:lockfile) do
      Dependabot::DependencyFile.new(
        name: "package-lock.json",
        directory: "/",
        content: {
          "lockfileVersion" => 3,
          "packages" => {
            "" => { "name" => "app", "version" => "1.0.0" },
            "node_modules/lodash" => {
              "version" => "4.17.21",
              "resolved" => "https://registry.npmjs.org/lodash/-/lodash-4.17.21.tgz"
            },
            "node_modules/@scope/pkg" => {
              "version" => "1.2.3",
              "resolved" => "https://npm.pkg.github.com/download/@scope/pkg/1.2.3/abc"
            },
            "node_modules/my-is-number" => {
              "name" => "is-number",
              "version" => "7.0.0",
              "resolved" => "https://registry.npmjs.org/is-number/-/is-number-7.0.0.tgz"
            },
            "node_modules/git-dep" => {
              "version" => "1.0.0",
              "resolved" => "git+ssh://git@github.com/org/git-dep.git#deadbeef"
            },
            "node_modules/bundled-dep" => {
              "version" => "0.1.0",
              "inBundle" => true
            }
          }
        }.to_json
      )
    end

    it "extracts resolved URLs for registry, private, aliased, and git dependencies" do
      expect(source_urls).to eq(
        "lodash@4.17.21" => "https://registry.npmjs.org/lodash/-/lodash-4.17.21.tgz",
        "@scope/pkg@1.2.3" => "https://npm.pkg.github.com/download/@scope/pkg/1.2.3/abc",
        "is-number@7.0.0" => "https://registry.npmjs.org/is-number/-/is-number-7.0.0.tgz",
        "git-dep@1.0.0" => "git+ssh://git@github.com/org/git-dep.git#deadbeef"
      )
    end
  end

  context "with an npm v1 package-lock.json" do
    let(:package_manager) { Dependabot::NpmAndYarn::NpmPackageManager::NAME }
    let(:lockfile) do
      Dependabot::DependencyFile.new(
        name: "package-lock.json",
        directory: "/",
        content: {
          "lockfileVersion" => 1,
          "dependencies" => {
            "express" => {
              "version" => "4.18.2",
              "resolved" => "https://registry.npmjs.org/express/-/express-4.18.2.tgz",
              "dependencies" => {
                "ms" => {
                  "version" => "2.0.0",
                  "resolved" => "https://registry.npmjs.org/ms/-/ms-2.0.0.tgz"
                }
              }
            }
          }
        }.to_json
      )
    end

    it "extracts nested v1 resolved URLs" do
      expect(source_urls).to eq(
        "express@4.18.2" => "https://registry.npmjs.org/express/-/express-4.18.2.tgz",
        "ms@2.0.0" => "https://registry.npmjs.org/ms/-/ms-2.0.0.tgz"
      )
    end
  end

  context "with a yarn.lock" do
    let(:package_manager) { Dependabot::NpmAndYarn::YarnPackageManager::NAME }
    let(:lockfile) do
      Dependabot::DependencyFile.new(name: "yarn.lock", directory: "/", content: "")
    end

    let(:parsed_records) do
      {
        "lodash@^4.17.0, lodash@^4.17.21" => Dependabot::NpmAndYarn::FileParser::YarnLock::Record.new(
          {
            "version" => "4.17.21",
            "resolved" => "https://registry.yarnpkg.com/lodash/-/lodash-4.17.21.tgz#abc"
          },
          path: "/yarn.lock",
          context: "record[0]"
        ),
        "my-alias@npm:is-number@^7.0.0" => Dependabot::NpmAndYarn::FileParser::YarnLock::Record.new(
          {
            "version" => "7.0.0",
            "resolved" => "https://registry.yarnpkg.com/is-number/-/is-number-7.0.0.tgz#def"
          },
          path: "/yarn.lock",
          context: "record[1]"
        ),
        "@scope/berry-pkg@npm:^2.0.0" => Dependabot::NpmAndYarn::FileParser::YarnLock::Record.new(
          {
            "version" => "2.1.0",
            "resolution" =>
              "@scope/berry-pkg@npm:2.1.0::__archiveUrl=https%3A%2F%2Fprivate.example.com%2Fberry-pkg-2.1.0.tgz"
          },
          path: "/yarn.lock",
          context: "record[2]"
        )
      }
    end

    before do
      yarn_lock = instance_double(Dependabot::NpmAndYarn::FileParser::YarnLock, parsed: parsed_records)
      allow(Dependabot::NpmAndYarn::FileParser::YarnLock).to receive(:new).with(lockfile).and_return(yarn_lock)
    end

    it "extracts yarn v1 resolved URLs, aliased packages, and berry archive URLs" do
      expect(source_urls).to eq(
        "lodash@4.17.21" => "https://registry.yarnpkg.com/lodash/-/lodash-4.17.21.tgz#abc",
        "is-number@7.0.0" => "https://registry.yarnpkg.com/is-number/-/is-number-7.0.0.tgz#def",
        "@scope/berry-pkg@2.1.0" => "https://private.example.com/berry-pkg-2.1.0.tgz"
      )
    end
  end

  context "with a pnpm-lock.yaml" do
    let(:package_manager) { Dependabot::NpmAndYarn::PNPMPackageManager::NAME }
    let(:lockfile) do
      Dependabot::DependencyFile.new(
        name: "pnpm-lock.yaml",
        directory: "/",
        content: <<~YAML
          lockfileVersion: '9.0'
          packages:
            '@scope/private@1.0.3':
              resolution: {integrity: sha512-abc, tarball: https://npm.pkg.github.com/download/@scope/private/1.0.3/xyz}
            'lodash@4.17.21':
              resolution: {integrity: sha512-def}
            'git-pkg@https://github.com/org/git-pkg.git#deadbeef':
              name: git-pkg
              version: 1.0.0
              resolution: {type: git, repo: https://github.com/org/git-pkg.git, commit: deadbeef}
        YAML
      )
    end

    it "extracts tarball and git URLs from pnpm packages" do
      expect(source_urls).to eq(
        "@scope/private@1.0.3" => "https://npm.pkg.github.com/download/@scope/private/1.0.3/xyz",
        "git-pkg@1.0.0" => "https://github.com/org/git-pkg.git#deadbeef"
      )
    end
  end
end
