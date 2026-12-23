# typed: false
# frozen_string_literal: true

# Sorbet cannot resolve fixtures and matchers in class-scope generated examples.

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/composer/file_updater/lockfile_updater"

RSpec.describe Dependabot::Composer::FileUpdater::LockfileUpdater do
  let(:updater) do
    described_class.new(
      dependency_files: files,
      dependencies: [dependency],
      credentials: credentials
    )
  end

  let(:credentials) do
    [{
      "type" => "git_source",
      "host" => "github.com",
      "username" => "x-access-token",
      "password" => "token"
    }]
  end
  let(:files) { project_dependency_files(project_name) }
  let(:project_name) { "exact_version" }

  let(:dependency) do
    Dependabot::Dependency.new(
      name: "monolog/monolog",
      version: "1.22.1",
      requirements: requirements,
      previous_version: "1.0.1",
      previous_requirements: previous_requirements,
      package_manager: "composer"
    )
  end
  let(:requirements) do
    [{
      file: "composer.json",
      requirement: "1.22.1",
      groups: [],
      source: nil
    }]
  end
  let(:previous_requirements) do
    [{
      file: "composer.json",
      requirement: "1.0.1",
      groups: [],
      source: nil
    }]
  end
  let(:tmp_path) { Dependabot::Utils::BUMP_TMP_DIR_PATH }

  before { FileUtils.mkdir_p(tmp_path) }

  describe "the updated lockfile" do
    subject(:updated_lockfile_content) do
      raw = updater.updated_lockfile_content
      JSON.parse(raw).to_json
    end

    let(:updated_package_versions) do
      JSON.parse(updated_lockfile_content).fetch("packages").to_h do |package|
        [package.fetch("name"), package.fetch("version")]
      end
    end

    it "has details of the updated item" do
      expect(updated_lockfile_content).to include("\"version\":\"1.22.1\"")
    end

    it { is_expected.to include "\"prefer-stable\":false" }

    context "when an old version of PHP is specified" do
      context "when specified as a platform requirement" do
        let(:project_name) { "old_php_platform" }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "illuminate/support",
            version: "5.4.36",
            requirements: [{
              file: "composer.json",
              requirement: "^5.2.0",
              groups: ["runtime"],
              source: nil
            }],
            previous_version: "5.2.7",
            previous_requirements: [{
              file: "composer.json",
              requirement: "^5.2.0",
              groups: ["runtime"],
              source: nil
            }],
            package_manager: "composer"
          )
        end

        it "has details of the updated item" do
          expect(updated_lockfile_content).to include("\"version\":\"v5.4.36\"")
        end
      end

      context "with an application using a >= PHP constraint" do
        let(:project_name) { "php_specified" }

        let(:dependency) do
          Dependabot::Dependency.new(
            name: "phpdocumentor/reflection-docblock",
            version: "4.3.1",
            requirements: [{
              file: "composer.json",
              requirement: "4.3.1",
              groups: ["runtime"],
              source: nil
            }],
            previous_version: "2.0.4",
            previous_requirements: [{
              file: "composer.json",
              requirement: "2.0.4",
              groups: ["runtime"],
              source: nil
            }],
            package_manager: "composer"
          )
        end

        it "has details of the updated item" do
          expect(updated_lockfile_content).to include("\"version\":\"4.3.1\"")
        end
      end

      context "with an application using a ^ PHP constraint" do
        let(:project_name) { "php_specified_min_invalid" }

        let(:dependency) do
          Dependabot::Dependency.new(
            name: "phpdocumentor/reflection-docblock",
            version: "3.3.2",
            requirements: [{
              file: "composer.json",
              requirement: "3.3.2",
              groups: ["runtime"],
              source: nil
            }],
            previous_version: "2.0.4",
            previous_requirements: [{
              file: "composer.json",
              requirement: "2.0.4",
              groups: ["runtime"],
              source: nil
            }],
            package_manager: "composer"
          )
        end

        it "has details of the updated item" do
          expect(updated_lockfile_content).to include("\"version\":\"3.3.2\"")
        end

        %w(require requires).each do |wording|
          context "when Composer reports an implicit PHP requirement using #{wording}" do
            it "retries with a PHP version satisfying the dependency requirement" do
              allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
                .with(hash_including(function: "get_content_hash")).and_return("updated-content-hash")

              expect(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
                .with(hash_including(function: "update")).ordered do
                  manifest = JSON.parse(File.read("composer.json"))
                  expect(manifest.dig("config", "platform", "php")).to eq("5.2.0")

                  raise Dependabot::SharedHelpers::HelperSubprocessFailed.new(
                    message: "phpdocumentor/reflection-docblock 3.3.2 #{wording} php ^5.3.0 -> " \
                             "your php version (5.2.0) does not satisfy that requirement.",
                    error_context: {}
                  )
                end
              expect(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
                .with(hash_including(function: "update")).ordered do
                  manifest = JSON.parse(File.read("composer.json"))
                  expect(manifest.dig("config", "platform", "php")).to eq("5.3.0")

                  lockfile = JSON.parse(files.find { |file| file.name == "composer.lock" }.content)
                  lockfile.fetch("packages") << { "name" => dependency.name, "version" => dependency.version }
                  { "composer.lock" => JSON.generate(lockfile) }
                end

              expect(updated_lockfile_content).to include("\"version\":\"3.3.2\"")
            end

            it "raises a dependency resolution error when PHP constraints are incompatible" do
              message = "Your requirements could not be resolved to an installable set of packages.\n" \
                        "phpdocumentor/reflection-docblock 3.3.2 #{wording} php >=7.0 -> " \
                        "your php version (5.2.0) does not satisfy that requirement."

              expect(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
                .with(hash_including(function: "update")).once.and_raise(
                  Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: message, error_context: {})
                )

              expect { updater.updated_lockfile_content }
                .to raise_error(Dependabot::DependencyFileNotResolvable, /#{Regexp.escape(message)}/)
            end
          end
        end
      end

      context "when an extension is specified that we don't have" do
        let(:project_name) { "missing_extension" }
        let(:dependency) do
          Dependabot::Dependency.new(
            name: "illuminate/support",
            version: "5.4.36",
            requirements: [{
              file: "composer.json",
              requirement: "^5.2.0",
              groups: ["runtime"],
              source: nil
            }],
            previous_version: "5.2.7",
            previous_requirements: [{
              file: "composer.json",
              requirement: "^5.2.0",
              groups: ["runtime"],
              source: nil
            }],
            package_manager: "composer"
          )
        end

        it "has details of the updated item" do
          expect(updated_lockfile_content).to include("\"version\":\"v5.4.36\"")
          expect(updated_lockfile_content)
            .to include("\"platform-overrides\":{\"php\":\"5.6.4\"}")
        end
      end
    end

    context "with a plugin that would cause errors (composer v2)" do
      let(:project_name) { "plugin" }

      it "raises a helpful error" do
        expect { updated_lockfile_content }.to raise_error do |error|
          expect(error.message).to include("Your requirements could not be resolved to an installable set of packages.")
          expect(error.message).to include("requires composer-plugin-api ^1.0 -> found composer-plugin-api[2.9.0]")
          expect(error).to be_a Dependabot::DependencyFileNotResolvable
        end
      end
    end

    context "with a plugin that conflicts with the current composer version v2" do
      let(:project_name) { "outdated_flex" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "symphony/lock",
          version: "4.1.3",
          requirements: [{
            file: "composer.json",
            requirement: "^4.1",
            groups: ["runtime"],
            source: nil
          }],
          previous_version: "4.1.1",
          previous_requirements: [{
            file: "composer.json",
            requirement: "^4.1",
            groups: ["runtime"],
            source: nil
          }],
          package_manager: "composer"
        )
      end

      it "raises a helpful error" do
        expect { updated_lockfile_content }.to raise_error do |error|
          expect(error.message).to include("Your requirements could not be resolved to an installable set of packages.")
          expect(error.message).to include("requires composer-plugin-api ^1.0 -> found composer-plugin-api[2.9.0]")
          expect(error).to be_a Dependabot::DependencyFileNotResolvable
        end
      end
    end

    context "when PHP runs out of memory" do
      before do
        allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess).and_raise(
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: oom_message, error_context: {})
        )
      end

      context "when it hits the memory limit" do
        let(:oom_message) { "Allowed memory size of 134217728 bytes exhausted (tried to allocate 20480 bytes)" }

        it "raises a Dependabot::OutOfMemory error" do
          expect { updated_lockfile_content }.to raise_error(Dependabot::OutOfMemory)
        end
      end

      context "when the OS can't allocate memory" do
        let(:oom_message) do
          "mmap() failed: [12] Cannot allocate memory\n\n" \
            "mmap() failed: [12] Cannot allocate memory\nOut of memory"
        end

        it "raises a Dependabot::OutOfMemory error" do
          expect { updated_lockfile_content }.to raise_error(Dependabot::OutOfMemory)
        end
      end
    end

    context "when an environment variable is required (composer v2)" do
      let(:project_name) { "env_variable" }

      context "when it hasn't been provided" do
        it "does not attempt to download and has details of the updated item" do
          expect(updated_lockfile_content).to include("\"version\":\"5.9.2\"")
        end
      end
    end

    context "with a path source" do
      let(:project_name) { "path_source" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "monolog/monolog",
          version: "1.22.1",
          requirements: [{
            file: "composer.json",
            requirement: "1.22.*",
            groups: [],
            source: nil
          }],
          previous_version: "1.0.1",
          previous_requirements: [{
            file: "composer.json",
            requirement: "1.0.*",
            groups: [],
            source: nil
          }],
          package_manager: "composer"
        )
      end

      it "has details of the updated item" do
        expect(updated_lockfile_content).to include("\"version\":\"1.22.1\"")
      end
    end

    context "with a dev-prefixed path source" do
      let(:project_name) { "path_source_with_dev_prefix" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "monolog/monolog",
          version: "1.22.1",
          requirements: [{
            file: "composer.json",
            requirement: "1.22.*",
            groups: [],
            source: nil
          }],
          previous_version: "1.0.1",
          previous_requirements: [{
            file: "composer.json",
            requirement: "1.0.*",
            groups: [],
            source: nil
          }],
          package_manager: "composer"
        )
      end

      it "successfully updates the item without a version mismatch" do
        updated_dep = JSON.parse(updated_lockfile_content)
                          .fetch("packages")
                          .find { |p| p["name"] == "monolog/monolog" }

        expect(updated_dep.fetch("version")).to eq("1.22.1")
      end
    end

    context "when the new version is covered by the old requirements" do
      let(:project_name) { "covered_version" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "monolog/monolog",
          version: "1.0.2",
          requirements: [{
            file: "composer.json",
            requirement: "1.0.*",
            groups: [],
            source: nil
          }],
          previous_version: "1.0.0",
          previous_requirements: [{
            file: "composer.json",
            requirement: "1.0.*",
            groups: [],
            source: nil
          }],
          package_manager: "composer"
        )
      end

      it "has details of the updated item" do
        updated_dep = JSON.parse(updated_lockfile_content)
                          .fetch("packages")
                          .find { |p| p["name"] == "monolog/monolog" }

        expect(updated_dep.fetch("version")).to eq("1.0.2")
      end
    end

    context "when the dependency is a development dependency" do
      let(:project_name) { "development_dependencies" }

      it "has details of the updated item" do
        expect(updated_lockfile_content).to include("\"version\":\"1.22.1\"")
      end
    end

    context "when the dependency is a subdependency" do
      let(:project_name) { "subdependency_update_required" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "example/transitive-package",
          version: "1.1.0",
          previous_version: "1.0.0",
          requirements: [],
          previous_requirements: [],
          package_manager: "composer"
        )
      end

      it "updates the subdependency without changing the locked root version" do
        expect(updated_package_versions).to eq(
          "example/root-package" => "1.0.0",
          "example/transitive-package" => "1.1.0"
        )
      end

      context "when it is limited by a library's PHP version" do
        let(:project_name) { "php_specified_in_library" }

        let(:dependency) do
          Dependabot::Dependency.new(
            name: "doctrine/inflector",
            version: "1.1.0",
            previous_version: "1.0",
            requirements: [],
            previous_requirements: [],
            package_manager: "composer"
          )
        end

        it "has details of the updated item" do
          expect(updated_lockfile_content).to include("\"version\":\"v1.1.0\"")
          expect(updated_lockfile_content)
            .to include("90b2128806bfde671b6952ab8bea493942c1fdae")
        end
      end
    end

    context "with a private registry" do
      let(:project_name) { "private_registry" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "dependabot/dummy-pkg-a",
          version: "2.2.0",
          previous_version: "2.1.0",
          requirements: [{
            file: "composer.json",
            requirement: "*",
            groups: [],
            source: nil
          }],
          previous_requirements: [{
            file: "composer.json",
            requirement: "*",
            groups: [],
            source: nil
          }],
          package_manager: "composer"
        )
      end

      before { `composer clear-cache --quiet` }

      context "with good credentials" do
        let(:gemfury_deploy_token) { ENV.fetch("GEMFURY_DEPLOY_TOKEN", nil) }
        let(:credentials) do
          [{
            "type" => "git_source",
            "host" => "github.com",
            "username" => "x-access-token",
            "password" => "token"
          }, {
            "type" => "composer_repository",
            "registry" => "php.fury.io",
            "username" => gemfury_deploy_token,
            "password" => ""
          }]
        end

        it "has details of the updated item" do
          skip("skipped because env var GEMFURY_DEPLOY_TOKEN is not set") if gemfury_deploy_token.nil?
          expect(updated_lockfile_content).to include("\"version\":\"2.2.0\"")
        end
      end
    end

    context "with a laravel nova" do
      let(:project_name) { "laravel_nova" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "laravel/nova",
          version: "4.22.1",
          previous_version: "2.0.7",
          requirements: [{
            file: "composer.json",
            requirement: "*",
            groups: [],
            source: nil
          }],
          previous_requirements: [{
            file: "composer.json",
            requirement: "*",
            groups: [],
            source: nil
          }],
          package_manager: "composer"
        )
      end

      before { `composer clear-cache --quiet` }

      context "with bad credentials" do
        let(:credentials) do
          [{
            "type" => "git_source",
            "host" => "github.com",
            "username" => "x-access-token",
            "password" => "token"
          }, {
            "type" => "composer_repository",
            "registry" => "nova.laravel.com",
            "username" => "username",
            "password" => "password"
          }]
        end

        it "does not attempt to download and has details of the updated item" do
          expect(updated_lockfile_content).to include("\"version\":\"4.22.1\"")
        end
      end
    end

    context "when another dependency has git source with a bad reference" do
      let(:project_name) { "git_source_bad_ref" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "symfony/polyfill-mbstring",
          version: "1.6.0",
          requirements: [{
            file: "composer.json",
            requirement: "1.6.0",
            groups: [],
            source: nil
          }],
          previous_version: "1.0.1",
          previous_requirements: [{
            file: "composer.json",
            requirement: "1.0.1",
            groups: [],
            source: nil
          }],
          package_manager: "composer"
        )
      end

      it "does not attempt to install it and has details of the updated item" do
        expect(updated_lockfile_content).to include("\"version\":\"v1.6.0\"")
      end
    end

    context "when another dependency has git source with a bad commit" do
      let(:project_name) { "git_source_bad_commit" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "symfony/polyfill-mbstring",
          version: "1.6.0",
          requirements: [{
            file: "composer.json",
            requirement: "1.6.0",
            groups: [],
            source: nil
          }],
          previous_version: "1.0.1",
          previous_requirements: [{
            file: "composer.json",
            requirement: "1.0.1",
            groups: [],
            source: nil
          }],
          package_manager: "composer"
        )
      end

      it "does not attempt to install it and has details of the updated item" do
        expect(updated_lockfile_content).to include("\"version\":\"v1.6.0\"")
      end
    end

    context "with a git source using no-api" do
      let(:project_name) { "git_source_no_api" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "symfony/polyfill-mbstring",
          version: "1.6.0",
          requirements: [{
            file: "composer.json",
            requirement: "1.6.0",
            groups: [],
            source: nil
          }],
          previous_version: "1.0.1",
          previous_requirements: [{
            file: "composer.json",
            requirement: "1.0.1",
            groups: [],
            source: nil
          }],
          package_manager: "composer"
        )
      end

      it "updates the lockfile correctly" do
        # Doesn't update the commit SHA of the git dependency
        expect(updated_lockfile_content)
          .to include('"5267b03b1e4861c4657ede17a88f13ef479db482"')
        expect(updated_lockfile_content)
          .not_to include('"303b8a83c87d5c6d749926cf02620465a5dcd0f2"')
        expect(updated_lockfile_content).to include('"version":"dev-example"')

        # Does update the specified dependency
        expect(updated_lockfile_content)
          .to include('"2ec8b39c38cb16674bbf3fea2b6ce5bf117e1296"')
        expect(updated_lockfile_content).to include('"version":"v1.6.0"')

        # Cleans up the additions we made
        expect(updated_lockfile_content).not_to include('"support": {')
      end
    end

    context "when another dependency has an unreachable git source" do
      let(:project_name) { "git_source_unreachable" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "symfony/polyfill-mbstring",
          version: "1.6.0",
          requirements: [{
            file: "composer.json",
            requirement: "1.6.0",
            groups: [],
            source: nil
          }],
          previous_version: "1.0.1",
          previous_requirements: [{
            file: "composer.json",
            requirement: "1.0.1",
            groups: [],
            source: nil
          }],
          package_manager: "composer"
        )
      end

      it "raises a helpful errors" do
        expect { updated_lockfile_content }.to raise_error do |error|
          expect(error).to be_a Dependabot::GitDependenciesNotReachable
          expect(error.dependency_urls)
            .to eq(["https://github.com/no-exist-sorry/monolog.git"])
        end
      end
    end

    context "when there are patches" do
      let(:project_name) { "patches" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "ehime/hello-world",
          version: "1.0.5",
          requirements: [{
            file: "composer.json",
            requirement: "1.0.5",
            groups: [],
            source: nil
          }],
          previous_version: "1.0.4",
          previous_requirements: [{
            file: "composer.json",
            requirement: "1.0.4",
            groups: [],
            source: nil
          }],
          package_manager: "composer"
        )
      end

      it "doesn't strip the patches" do
        lockfile_data = JSON.parse(updated_lockfile_content)

        updated_dep = lockfile_data.fetch("packages").find { |p| p["name"] == "ehime/hello-world" }

        patches_applied = updated_dep.dig("extra", "patches_applied")
        expect(patches_applied).to include("[PATCH] markdown modified")
      end
    end

    context "when testing regression spec for media-organizer" do
      let(:project_name) { "media_organizer" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "monolog/monolog",
          version: "1.23.0",
          requirements: [{
            file: "composer.json",
            requirement: "~1.0",
            groups: [],
            source: nil
          }],
          previous_version: "1.20.0",
          previous_requirements: [{
            file: "composer.json",
            requirement: "~1.0",
            groups: [],
            source: nil
          }],
          package_manager: "composer"
        )
      end

      it "has details of the updated item" do
        updated_dep = JSON.parse(updated_lockfile_content)
                          .fetch("packages-dev")
                          .find { |p| p["name"] == "monolog/monolog" }

        expect(Gem::Version.new(updated_dep.fetch("version")))
          .to be >= Gem::Version.new("1.23.0")
      end
    end

    context "when a subdependency needs to be updated" do
      let(:project_name) { "subdependency_update_required" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "example/root-package",
          version: "1.2.0",
          requirements: [{
            file: "composer.json",
            requirement: "^1.2.0",
            groups: ["runtime"],
            source: nil
          }],
          previous_version: "1.0.0",
          previous_requirements: [{
            file: "composer.json",
            requirement: "^1.0.0",
            groups: ["runtime"],
            source: nil
          }],
          package_manager: "composer"
        )
      end

      it "updates the root dependency and its incompatible locked subdependency" do
        expect(updated_package_versions).to eq(
          "example/root-package" => "1.2.0",
          "example/transitive-package" => "2.0.0"
        )
      end
    end

    context "when updating to a specific version when reqs would allow higher" do
      let(:project_name) { "subdependency_update_required" }

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "example/root-package",
          version: "1.1.0",
          requirements: [{
            file: "composer.json",
            requirement: "^1.0.0",
            groups: ["runtime"],
            source: nil
          }],
          previous_version: "1.0.0",
          previous_requirements: [{
            file: "composer.json",
            requirement: "^1.0.0",
            groups: ["runtime"],
            source: nil
          }],
          package_manager: "composer"
        )
      end

      it "locks the requested root version instead of the higher compatible candidate" do
        expect(updated_package_versions.fetch("example/root-package")).to eq("1.1.0")
      end
    end

    context "with a missing git repository source" do
      let(:project_name) { "git_source_unreachable" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "symfony/polyfill-mbstring",
          version: "1.0.1",
          requirements: [{
            file: "composer.json",
            requirement: "1.0.1",
            groups: ["runtime"],
            source: nil
          }],
          previous_version: "1.0.1",
          previous_requirements: [{
            file: "composer.json",
            requirement: "1.0.1",
            groups: ["runtime"],
            source: nil
          }],
          package_manager: "composer"
        )
      end

      it "raises a Dependabot::DependencyFileNotResolvable error" do
        expect { updated_lockfile_content }
          .to raise_error(Dependabot::GitDependenciesNotReachable) do |error|
            expect(error.dependency_urls)
              .to eq(["https://github.com/no-exist-sorry/monolog.git"])
          end
      end
    end

    context "with a missing vcs repository source" do
      let(:project_name) { "vcs_source_unreachable" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "symfony/polyfill-mbstring",
          version: "1.0.1",
          requirements: [{
            file: "composer.json",
            requirement: "1.0.1",
            groups: ["runtime"],
            source: nil
          }],
          previous_version: "1.0.1",
          previous_requirements: [{
            file: "composer.json",
            requirement: "1.0.1",
            groups: ["runtime"],
            source: nil
          }],
          package_manager: "composer"
        )
      end

      it "raises a Dependabot::DependencyFileNotResolvable error" do
        expect { updated_lockfile_content }
          .to raise_error(Dependabot::GitDependenciesNotReachable) do |error|
            expect(error.dependency_urls)
              .to eq(["https://github.com/dependabot-fixtures/this-repo-does-not-exist.git"])
          end
      end
    end

    context "with an explicitly configured platform extension" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "mongodb/mongodb",
          version: "2.4.3",
          requirements: [{ file: "composer.json", requirement: "^2.4.2", groups: ["runtime"], source: nil }],
          previous_version: "2.4.2",
          previous_requirements: [{ file: "composer.json", requirement: "^2.4.2", groups: ["runtime"], source: nil }],
          package_manager: "composer"
        )
      end
      let(:original_lockfile) do
        {
          "content-hash" => "old",
          "packages" => [{ "name" => "mongodb/mongodb", "version" => "2.4.2" }],
          "packages-dev" => [],
          "platform-overrides" => { "ext-mongodb" => "2.4.0" }
        }
      end
      let(:files) do
        [
          Dependabot::DependencyFile.new(
            name: "composer.json",
            content: JSON.pretty_generate(
              "require" => {
                "php" => ">=8.1",
                "ext-mongodb" => "^2.4",
                "mongodb/mongodb" => "^2.4.2",
                "vendor/needs-ext" => "^1.0"
              },
              "config" => { "platform" => { "ext-mongodb" => "2.4.0" } }
            )
          ),
          Dependabot::DependencyFile.new(name: "composer.lock", content: JSON.pretty_generate(original_lockfile))
        ]
      end
      let(:written_manifests) { [] }
      let(:responses) { [] }

      before do
        allow(updater).to receive(:run_update_helper) do
          written_manifests << JSON.parse(File.read("composer.json"))
          response = responses.shift
          raise response if response.is_a?(Exception)

          response
        end
        allow(updater).to receive(:replace_content_hash) { |content| content }
      end

      def missing_platform_error(problem)
        Dependabot::SharedHelpers::HelperSubprocessFailed.new(
          message: "Your requirements could not be resolved to an installable set of packages.\n\n" \
                   "  Problem 1\n    - #{problem}",
          error_context: {}
        )
      end

      context "when the update requires an incompatible extension version" do
        let(:responses) do
          [missing_platform_error(
            "mongodb/mongodb 2.5.0 requires ext-mongodb ^2.5 -> it has the wrong version installed (2.4.0)."
          )]
        end

        it "does not override the explicit platform version" do
          expect { updated_lockfile_content }.to raise_error(Dependabot::DependencyFileNotResolvable)
          expect(written_manifests.length).to eq(1)
          expect(written_manifests.first.dig("config", "platform", "ext-mongodb")).to eq("2.4.0")
        end
      end

      context "when a root requirement conflicts with the explicit platform version" do
        let(:responses) do
          [missing_platform_error(
            "PHP extension ext-mongodb ^2.5 but it has the wrong version installed (2.4.0)"
          )]
        end

        it "raises a DependencyFileNotResolvable error with the Composer diagnostic" do
          expect { updated_lockfile_content }
            .to raise_error(Dependabot::DependencyFileNotResolvable, /PHP extension ext-mongodb/)
          expect(written_manifests.length).to eq(1)
        end
      end

      context "when a transitive requirement needs an extension disabled with false" do
        let(:files) do
          [
            Dependabot::DependencyFile.new(
              name: "composer.json",
              content: JSON.pretty_generate(
                "require" => { "php" => ">=8.1", "mongodb/mongodb" => "^2.4.2", "vendor/needs-ext" => "^1.0" },
                "config" => { "platform" => { "ext-foo" => false } }
              )
            ),
            Dependabot::DependencyFile.new(name: "composer.lock", content: JSON.pretty_generate(original_lockfile))
          ]
        end
        let(:responses) do
          [missing_platform_error(
            "vendor/needs-ext 1.0.0 requires ext-foo >=1.2 -> it is disabled by your platform config."
          )]
        end

        it "does not retry and keeps the Composer diagnostic" do
          expect { updated_lockfile_content }
            .to raise_error(Dependabot::DependencyFileNotResolvable, /ext-foo >=1.2/)
          expect(written_manifests.length).to eq(1)
          expect(written_manifests.first.dig("config", "platform", "ext-foo")).to be(false)
        end
      end

      context "when an undeclared extension is missing" do
        let(:responses) do
          [
            missing_platform_error("vendor/needs-ext 1.0.0 requires ext-foo ^1.2 -> it is missing from your system."),
            {
              "composer.lock" => JSON.pretty_generate(
                original_lockfile.merge(
                  "packages" => [{ "name" => "mongodb/mongodb", "version" => "2.4.3" }],
                  "platform-overrides" => { "ext-mongodb" => "2.4.0", "ext-foo" => "1.2", "php" => "8.1" }
                )
              )
            }
          ]
        end

        it "synthesizes the missing extension and restores the original platform overrides" do
          lockfile = JSON.parse(updater.updated_lockfile_content)

          expect(written_manifests.length).to eq(2)
          expect(written_manifests.last.dig("config", "platform"))
            .to eq("ext-mongodb" => "2.4.0", "ext-foo" => "1.2", "php" => "8.1")
          expect(lockfile["platform-overrides"]).to eq("ext-mongodb" => "2.4.0")
          expect(lockfile["packages"]).to eq([{ "name" => "mongodb/mongodb", "version" => "2.4.3" }])
        end
      end
    end
  end
end
