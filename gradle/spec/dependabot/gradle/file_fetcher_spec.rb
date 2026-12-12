# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/gradle/file_fetcher"
require_common_spec "file_fetchers/shared_examples_for_file_fetchers"

RSpec.describe Dependabot::Gradle::FileFetcher do
  let(:credentials) do
    [{
      "type" => "git_source",
      "host" => "github.com",
      "username" => "x-access-token",
      "password" => "token"
    }]
  end
  let(:url) { github_url + "repos/gocardless/bump/contents/" }
  let(:github_url) { "https://api.github.com/" }
  let(:directory) { "/" }
  let(:file_fetcher_instance) do
    described_class.new(source: source, credentials: credentials)
  end
  let(:source) do
    Dependabot::Source.new(
      provider: "github",
      repo: "gocardless/bump",
      directory: directory
    )
  end

  before { allow(file_fetcher_instance).to receive(:commit).and_return("sha") }

  it_behaves_like "a dependency file fetcher"

  def stub_content_request(path, fixture)
    stub_request(:get, File.join(url, path))
      .with(headers: { "Authorization" => "token token" })
      .to_return(
        status: 200,
        body: fixture("github", fixture),
        headers: { "content-type" => "application/json" }
      )
  end

  def stub_no_content_request(path)
    stub_request(:get, File.join(url, path))
      .with(headers: { "Authorization" => "token token" })
      .to_return(status: 404)
  end

  def stub_no_wrapper_files(prefix = "")
    stub_no_content_request("#{prefix}gradle/wrapper?ref=sha")
    stub_no_content_request("#{prefix}gradlew?ref=sha")
    stub_no_content_request("#{prefix}gradlew.bat?ref=sha")
  end

  def stub_no_plugin_source_files(*project_dirs)
    project_dirs.each do |project_dir|
      Dependabot::Gradle::FileFetcher::PLUGIN_SOURCE_SET_DIRS.each do |source_dir|
        path = project_dir == "." ? source_dir : File.join(project_dir, source_dir)
        stub_no_content_request("#{path}?ref=sha")
      end
    end
  end

  context "with a basic buildfile" do
    before do
      stub_no_content_request("gradle?ref=sha")
      stub_content_request("?ref=sha", "contents_java.json")
      stub_content_request("build.gradle?ref=sha", "contents_java_basic_buildfile.json")
      stub_no_content_request("gradle.lockfile?ref=sha")
      stub_no_wrapper_files
    end

    it "fetches the buildfile" do
      expect(file_fetcher_instance.files.count).to eq(1)
      expect(file_fetcher_instance.files.map(&:name))
        .to match_array(%w(build.gradle))
    end

    context "with gradle wrapper properties" do
      before do
        stub_content_request("?ref=sha", "contents_wrapper.json")
        stub_content_request("gradle/wrapper?ref=sha", "content_gradle_wrapper.json")
        stub_content_request("gradlew?ref=sha", "gradlew.json")
        stub_content_request("gradlew.bat?ref=sha", "gradlew.bat.json")
        stub_content_request("gradle/wrapper/gradle-wrapper.jar?ref=sha", "gradle-wrapper.jar.json")
        stub_content_request("gradle/wrapper/gradle-wrapper.properties?ref=sha", "gradle-wrapper.properties.json")
        stub_content_request("gradle.properties?ref=sha", "contents_gradle_properties.json")
      end

      it "fetches the wrapper files and gradle.properties" do
        expect(file_fetcher_instance.files.map(&:name)).to match_array(
          %w(
            build.gradle
            gradle.properties
            gradlew
            gradlew.bat
            gradle/wrapper/gradle-wrapper.jar
            gradle/wrapper/gradle-wrapper.properties
          )
        )
        wrapper_jar = file_fetcher_instance.files.find { |f| f.name.end_with?("gradle-wrapper.jar") }
        expect(wrapper_jar.content_encoding).to eq("base64")
      end
    end

    context "with version catalog" do
      before do
        stub_content_request("gradle?ref=sha", "content_gradle_toml.json")
        stub_content_request("gradle/libs.versions.toml?ref=sha", "libs_versions_toml.json")
      end

      it "fetches the toml file" do
        expect(file_fetcher_instance.files.count).to eq(2)
        expect(file_fetcher_instance.files.map(&:name))
          .to match_array(%w(build.gradle gradle/libs.versions.toml))
      end
    end

    context "with multiple version catalogs defined in settings.gradle.kts" do
      before do
        stub_content_request("?ref=sha", "contents_root_with_gradle_dir.json")
        stub_content_request("build.gradle.kts?ref=sha", "contents_kotlin_basic_buildfile.json")
        stub_content_request("settings.gradle.kts?ref=sha", "contents_multi_catalog_settings.json")
        stub_content_request("gradle?ref=sha", "contents_gradle_dir_with_catalogs.json")
        stub_content_request("gradle/libs.versions.toml?ref=sha", "libs_versions_toml.json")
        stub_content_request("gradle/tools.versions.toml?ref=sha", "tools_versions_toml.json")
        stub_content_request("gradle/plugins.versions.toml?ref=sha", "plugins_versions_toml.json")
        stub_no_content_request("gradle.lockfile?ref=sha")
      end

      it "fetches the buildfile, settings file, and all declared version catalog files" do
        fetched_files = file_fetcher_instance.files

        expect(fetched_files.map(&:name)).to match_array(
          %w(
            build.gradle.kts
            settings.gradle.kts
            gradle/libs.versions.toml
            gradle/tools.versions.toml
            gradle/plugins.versions.toml
          )
        )
      end

      context "when a catalog path escapes the repository" do
        before do
          stub_content_request("settings.gradle.kts?ref=sha", "contents_escaping_catalog_settings.json")
          stub_content_request("shared?ref=sha", "content_gradle_toml.json")
          stub_content_request("shared/libs.versions.toml?ref=sha", "libs_versions_toml.json")
          allow(Dependabot.logger).to receive(:warn)
        end

        it "skips it with a warning" do
          expect(file_fetcher_instance.files.map(&:name)).to match_array(
            %w(build.gradle.kts settings.gradle.kts gradle/libs.versions.toml)
          )
          expect(Dependabot.logger).to have_received(:warn)
            .with("Ignoring version catalog path outside the repository: ../shared/libs.versions.toml")
          expect(Dependabot.logger).to have_received(:warn)
            .with("Ignoring version catalog path outside the repository: /shared/libs.versions.toml")
        end
      end
    end

    context "with a settings.gradle" do
      before do
        stub_content_request("?ref=sha", "contents_java_with_settings.json")
        stub_content_request("settings.gradle?ref=sha", "contents_java_simple_settings.json")
        stub_content_request("app/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
        stub_no_content_request("app/gradle.lockfile?ref=sha")
      end

      it "fetches the main buildfile and subproject buildfile" do
        expect(file_fetcher_instance.files.count).to eq(3)
        expect(file_fetcher_instance.files.map(&:name))
          .to match_array(%w(build.gradle settings.gradle app/build.gradle))
      end

      context "when the subproject can't be found" do
        before do
          stub_request(:get, File.join(url, "app/build.gradle?ref=sha"))
            .with(headers: { "Authorization" => "token token" })
            .to_return(status: 404)
        end

        it "fetches the main buildfile" do
          expect(file_fetcher_instance.files.count).to eq(2)
          expect(file_fetcher_instance.files.map(&:name))
            .to match_array(%w(build.gradle settings.gradle))
        end
      end

      context "with versions catalog" do
        before do
          stub_content_request("gradle?ref=sha", "content_gradle_toml.json")
          stub_content_request("gradle/libs.versions.toml?ref=sha", "libs_versions_toml.json")
        end

        it "fetches the main buildfile and subproject buildfile and version catalog" do
          expect(file_fetcher_instance.files.count).to eq(4)
          expect(file_fetcher_instance.files.map(&:name))
            .to match_array(%w(build.gradle settings.gradle app/build.gradle gradle/libs.versions.toml))
        end
      end
    end

    context "with included builds" do
      context "when has buildSrc" do
        before do
          stub_content_request("buildSrc?ref=sha", "contents_java.json")
          stub_content_request("buildSrc/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("buildSrc/gradle.lockfile?ref=sha")
          stub_no_wrapper_files("buildSrc/")
          stub_no_plugin_source_files("buildSrc")
        end

        context "when the buildSrc is implicitly included" do
          before do
            stub_content_request("?ref=sha", "contents_java_with_buildsrc.json")
          end

          it "fetches all buildfiles" do
            expect(file_fetcher_instance.files.map(&:name))
              .to match_array(%w(build.gradle buildSrc/build.gradle))
          end

          context "with version catalog" do
            before do
              stub_content_request("gradle?ref=sha", "content_gradle_toml.json")
              stub_content_request("gradle/libs.versions.toml?ref=sha", "libs_versions_toml.json")
            end

            it "fetches all buildfiles and version catalog" do
              expect(file_fetcher_instance.files.map(&:name))
                .to match_array(%w(build.gradle buildSrc/build.gradle gradle/libs.versions.toml))
            end
          end
        end

        context "when the buildSrc is explicitly included" do
          before do
            stub_content_request("?ref=sha", "contents_java_with_buildsrc_and_settings.json")
            stub_content_request("settings.gradle?ref=sha", "contents_java_settings_explicit_buildsrc.json")
            stub_content_request("included?ref=sha", "contents_java.json")
            stub_content_request("included/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
            stub_no_content_request("included/gradle.lockfile?ref=sha")
            stub_no_wrapper_files("included/")
            stub_no_plugin_source_files("included")
          end

          it "doesn't fetch buildSrc buildfiles twice" do
            expect(file_fetcher_instance.files.map(&:name))
              .to match_array(
                %w(
                  build.gradle settings.gradle
                  buildSrc/build.gradle
                  included/build.gradle
                )
              )
          end
        end
      end

      context "when only one" do
        before do
          stub_content_request("?ref=sha", "contents_java_with_settings.json")
          stub_content_request("settings.gradle?ref=sha", "contents_java_settings_1_included_build.json")
          stub_content_request("build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("gradle.lockfile?ref=sha")
          stub_content_request("app/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("app/gradle.lockfile?ref=sha")
          stub_content_request("included?ref=sha", "contents_java_with_settings.json")
          stub_content_request("included/settings.gradle?ref=sha", "contents_java_simple_settings.json")
          stub_content_request("included/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("included/gradle.lockfile?ref=sha")
          stub_content_request("included/app/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("included/app/gradle.lockfile?ref=sha")
          stub_no_wrapper_files("included/")
          stub_no_plugin_source_files("included", "included/app")
        end

        it "fetches all buildfiles" do
          expect(file_fetcher_instance.files.map(&:name))
            .to match_array(
              %w(
                build.gradle settings.gradle
                app/build.gradle
                included/build.gradle included/settings.gradle
                included/app/build.gradle
              )
            )
        end
      end

      context "when multiple" do
        before do
          stub_content_request("?ref=sha", "contents_java_with_settings.json")
          stub_content_request("settings.gradle?ref=sha", "contents_java_settings_2_included_builds.json")
          stub_content_request("build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("gradle.lockfile?ref=sha")
          stub_content_request("app/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("app/gradle.lockfile?ref=sha")
          stub_content_request("included?ref=sha", "contents_java_with_settings.json")
          stub_content_request("included/settings.gradle?ref=sha", "contents_java_simple_settings.json")
          stub_content_request("included/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("included/gradle.lockfile?ref=sha")
          stub_content_request("included/app/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("included/app/gradle.lockfile?ref=sha")
          stub_content_request("included2?ref=sha", "contents_java_with_settings.json")
          stub_content_request("included2/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("included2/gradle.lockfile?ref=sha")
          stub_content_request("included2/settings.gradle?ref=sha", "contents_java_simple_settings.json")
          stub_content_request("included2/app/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("included2/app/gradle.lockfile?ref=sha")
          stub_no_wrapper_files("included/")
          stub_no_wrapper_files("included2/")
          stub_no_plugin_source_files("included", "included/app", "included2", "included2/app")
        end

        it "fetches all buildfiles" do
          expect(file_fetcher_instance.files.map(&:name))
            .to match_array(
              %w(
                build.gradle settings.gradle
                app/build.gradle
                included/build.gradle included/settings.gradle
                included/app/build.gradle
                included2/build.gradle included2/settings.gradle
                included2/app/build.gradle
              )
            )
        end
      end

      context "when nested included builds" do
        before do
          stub_content_request("?ref=sha", "contents_java_with_settings.json")
          stub_content_request("settings.gradle?ref=sha", "contents_java_settings_1_included_build.json")
          stub_content_request("build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("app/gradle.lockfile?ref=sha")
          stub_content_request("app/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("app/gradle.lockfile?ref=sha")
          stub_content_request("included?ref=sha", "contents_java_with_settings.json")
          stub_content_request("included/settings.gradle?ref=sha", "contents_java_settings_1_included_build.json")
          stub_content_request("included/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("included/gradle.lockfile?ref=sha")
          stub_content_request("included/app/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("included/app/gradle.lockfile?ref=sha")
          stub_content_request("included/included?ref=sha", "contents_java_with_settings.json")
          stub_content_request("included/included/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("included/included/gradle.lockfile?ref=sha")
          stub_content_request(
            "included/included/settings.gradle?ref=sha",
            "contents_java_settings_1_included_build.json"
          )
          stub_content_request("included/included/app/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("included/included/app/gradle.lockfile?ref=sha")
          stub_content_request("included/included/included?ref=sha", "contents_java_with_buildsrc.json")
          stub_content_request("included/included/included/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("included/included/included/gradle.lockfile?ref=sha")
          stub_content_request("included/included/included/buildSrc?ref=sha", "contents_java.json")
          stub_content_request(
            "included/included/included/buildSrc/build.gradle?ref=sha",
            "contents_java_basic_buildfile.json"
          )
          stub_no_wrapper_files("included/")
          stub_no_wrapper_files("included/included/")
          stub_no_wrapper_files("included/included/included/")
          stub_no_wrapper_files("included/included/included/buildSrc/")
          stub_no_plugin_source_files(
            "included",
            "included/app",
            "included/included",
            "included/included/app",
            "included/included/included",
            "included/included/included/buildSrc"
          )
        end

        it "fetches all buildfiles transitively" do
          expect(file_fetcher_instance.files.map(&:name))
            .to match_array(
              %w(
                build.gradle settings.gradle
                app/build.gradle
                included/build.gradle included/settings.gradle
                included/app/build.gradle
                included/included/build.gradle included/included/settings.gradle
                included/included/app/build.gradle
                included/included/included/build.gradle
                included/included/included/buildSrc/build.gradle
              )
            )
        end
      end

      context "when the root build includes itself" do
        before do
          stub_content_request("?ref=sha", "contents_java_with_settings.json")
          stub_content_request("settings.gradle?ref=sha", "contents_java_settings_self_included_build.json")
          stub_content_request("build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("gradle.lockfile?ref=sha")
          stub_content_request("app/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("app/gradle.lockfile?ref=sha")
          stub_content_request("included?ref=sha", "contents_java_with_settings.json")
          stub_content_request("included/settings.gradle?ref=sha", "contents_java_simple_settings.json")
          stub_content_request("included/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("included/gradle.lockfile?ref=sha")
          stub_content_request("included/app/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("included/app/gradle.lockfile?ref=sha")
          stub_no_wrapper_files("included/")
          stub_no_plugin_source_files("included", "included/app")
        end

        it "fetches each build only once" do
          expect(file_fetcher_instance.files.map(&:name))
            .to match_array(
              %w(
                build.gradle settings.gradle
                app/build.gradle
                included/build.gradle included/settings.gradle
                included/app/build.gradle
              )
            )
        end
      end

      context "when included builds form a cycle" do
        before do
          stub_content_request("?ref=sha", "contents_java_with_settings.json")
          stub_content_request("settings.gradle?ref=sha", "contents_java_settings_1_included_build.json")
          stub_content_request("build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("gradle.lockfile?ref=sha")
          stub_content_request("app/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("app/gradle.lockfile?ref=sha")
          stub_content_request("included?ref=sha", "contents_java_with_settings.json")
          stub_content_request("included/settings.gradle?ref=sha", "contents_java_settings_nested_included_build.json")
          stub_content_request("included/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("included/gradle.lockfile?ref=sha")
          stub_content_request("included/app/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("included/app/gradle.lockfile?ref=sha")
          stub_content_request("included/nested?ref=sha", "contents_java_with_settings.json")
          stub_content_request(
            "included/nested/settings.gradle?ref=sha",
            "contents_java_settings_parent_included_build.json"
          )
          stub_content_request("included/nested/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("included/nested/gradle.lockfile?ref=sha")
          stub_content_request("included/nested/app/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("included/nested/app/gradle.lockfile?ref=sha")
          stub_no_wrapper_files("included/")
          stub_no_wrapper_files("included/nested/")
          stub_no_plugin_source_files("included", "included/app", "included/nested", "included/nested/app")
        end

        it "fetches each build only once" do
          expect(file_fetcher_instance.files.map(&:name))
            .to match_array(
              %w(
                build.gradle settings.gradle
                app/build.gradle
                included/build.gradle included/settings.gradle
                included/app/build.gradle
                included/nested/build.gradle included/nested/settings.gradle
                included/nested/app/build.gradle
              )
            )
        end
      end

      context "when lockfile updater needs included build plugin sources" do
        before do
          stub_content_request("?ref=sha", "contents_java_with_settings.json")
          stub_content_request("settings.gradle?ref=sha", "contents_java_settings_1_included_build.json")
          stub_content_request("build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("gradle.lockfile?ref=sha")
          stub_content_request("app/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("app/gradle.lockfile?ref=sha")

          stub_content_request("included?ref=sha", "contents_included_with_convention_dir.json")
          stub_content_request("included/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_content_request("included/settings.gradle?ref=sha", "contents_java_settings_convention_subproject.json")
          stub_no_content_request("included/gradle.lockfile?ref=sha")

          stub_content_request("included/convention?ref=sha", "contents_included_convention_dir.json")
          stub_content_request("included/convention/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("included/convention/gradle.lockfile?ref=sha")

          stub_content_request(
            "included/convention/src/main/kotlin?ref=sha",
            "contents_included_convention_src_main_kotlin_dir.json"
          )
          stub_content_request(
            "included/convention/src/main/kotlin/AndroidLibraryConventionsPlugin.kt?ref=sha",
            "contents_included_android_library_conventions_plugin_kt.json"
          )

          stub_no_plugin_source_files("included", ".", "app")
          stub_no_content_request("included/convention/src/main/java?ref=sha")
          stub_no_content_request("included/convention/src/main/groovy?ref=sha")
          stub_no_content_request("included/convention/src/main/resources?ref=sha")

          stub_no_wrapper_files("included/")
          stub_no_wrapper_files("included/convention/")
        end

        it "fetches included build plugin implementation sources as support files" do
          file_names = file_fetcher_instance.files.map(&:name)
          plugin_source = file_fetcher_instance.files.find do |f|
            f.name == "included/convention/src/main/kotlin/AndroidLibraryConventionsPlugin.kt"
          end

          expect(file_names).to include("included/convention/src/main/kotlin/AndroidLibraryConventionsPlugin.kt")
          expect(plugin_source&.support_file).to be(true)
        end
      end

      context "when lockfile updater needs root subproject plugin sources" do
        before do
          stub_content_request("?ref=sha", "contents_java_with_settings.json")
          stub_content_request("settings.gradle?ref=sha", "contents_java_settings_with_build_logic_subproject.json")
          stub_content_request("build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("gradle.lockfile?ref=sha")

          stub_content_request("app/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("app/gradle.lockfile?ref=sha")

          stub_content_request("build-logic/convention/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("build-logic/convention/gradle.lockfile?ref=sha")

          stub_no_plugin_source_files(".", "app")
          stub_no_content_request("build-logic/convention/src/main/java?ref=sha")
          stub_content_request(
            "build-logic/convention/src/main/kotlin?ref=sha",
            "contents_build_logic_convention_src_main_kotlin_dir.json"
          )
          stub_no_content_request("build-logic/convention/src/main/groovy?ref=sha")
          stub_no_content_request("build-logic/convention/src/main/resources?ref=sha")
          stub_content_request(
            "build-logic/convention/src/main/kotlin/AndroidLibraryConventionsPlugin.kt?ref=sha",
            "contents_build_logic_convention_plugin_kt.json"
          )
        end

        it "fetches root subproject plugin implementation sources as support files" do
          file_names = file_fetcher_instance.files.map(&:name)
          plugin_source = file_fetcher_instance.files.find do |f|
            f.name == "build-logic/convention/src/main/kotlin/AndroidLibraryConventionsPlugin.kt"
          end

          expect(file_names).to include("build-logic/convention/src/main/kotlin/AndroidLibraryConventionsPlugin.kt")
          expect(plugin_source&.support_file).to be(true)
        end
      end

      context "when lockfile updater needs an included build's own root plugin sources" do
        before do
          stub_content_request("?ref=sha", "contents_java_with_settings.json")
          stub_content_request("settings.gradle?ref=sha", "contents_java_settings_1_included_build.json")
          stub_content_request("build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("gradle.lockfile?ref=sha")
          stub_content_request("app/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("app/gradle.lockfile?ref=sha")

          # The included build declares no settings.gradle of its own, so its convention
          # plugin source lives directly at the included build's own root directory.
          stub_content_request("included?ref=sha", "contents_java.json")
          stub_content_request("included/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("included/gradle.lockfile?ref=sha")
          stub_no_wrapper_files("included/")

          stub_no_plugin_source_files(".", "app")

          stub_no_content_request("included/src/main/java?ref=sha")
          stub_content_request(
            "included/src/main/kotlin?ref=sha",
            "contents_included_root_src_main_kotlin_dir.json"
          )
          stub_no_content_request("included/src/main/groovy?ref=sha")
          stub_no_content_request("included/src/main/resources?ref=sha")
          stub_content_request(
            "included/src/main/kotlin/AndroidLibraryConventionsPlugin.kt?ref=sha",
            "contents_included_root_android_library_conventions_plugin_kt.json"
          )
        end

        it "fetches the included build's own root plugin implementation sources as support files" do
          file_names = file_fetcher_instance.files.map(&:name)
          plugin_source = file_fetcher_instance.files.find do |f|
            f.name == "included/src/main/kotlin/AndroidLibraryConventionsPlugin.kt"
          end

          expect(file_names).to include("included/src/main/kotlin/AndroidLibraryConventionsPlugin.kt")
          expect(plugin_source&.support_file).to be(true)
        end
      end

      context "when a script plugin is present" do
        before do
          stub_content_request("?ref=sha", "contents_java_with_settings.json")
          stub_content_request("settings.gradle?ref=sha", "contents_java_settings_1_included_build.json")
          stub_content_request("build.gradle?ref=sha", "contents_java_buildfile.json")
          stub_no_content_request("gradle.lockfile?ref=sha")
          stub_content_request("gradle/dependencies.gradle?ref=sha", "contents_java_simple_settings.json")
          stub_content_request("app/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
          stub_no_content_request("app/gradle.lockfile?ref=sha")
          stub_content_request("included?ref=sha", "contents_java.json")
          stub_content_request("included/build.gradle?ref=sha", "contents_java_buildfile.json")
          stub_no_content_request("included/gradle.lockfile?ref=sha")
          stub_content_request("included/gradle/dependencies.gradle?ref=sha", "contents_java_simple_settings.json")
          stub_no_wrapper_files("included/")
          stub_no_plugin_source_files("included")
        end

        it "fetches script plugin of main and included build" do
          expect(file_fetcher_instance.files.map(&:name))
            .to match_array(
              %w(
                settings.gradle build.gradle
                app/build.gradle
                gradle/dependencies.gradle
                included/build.gradle
                included/gradle/dependencies.gradle
              )
            )
        end
      end
    end

    context "when only a settings.gradle is present" do
      before do
        stub_content_request("?ref=sha", "contents_java_only_settings.json")
        stub_content_request("app?ref=sha", "contents_java_subproject.json")
        stub_content_request("settings.gradle?ref=sha", "contents_java_simple_settings.json")
        stub_content_request("app/build.gradle?ref=sha", "contents_java_basic_buildfile.json")
        stub_no_content_request("app/gradle.lockfile?ref=sha")
      end

      it "fetches the main buildfile and subproject buildfile" do
        expect(file_fetcher_instance.files.count).to eq(2)
        expect(file_fetcher_instance.files.map(&:name))
          .to match_array(%w(settings.gradle app/build.gradle))
      end

      context "with version catalog" do
        before do
          stub_content_request("gradle?ref=sha", "content_gradle_toml.json")
          stub_content_request("gradle/libs.versions.toml?ref=sha", "libs_versions_toml.json")
        end

        it "fetches the main buildfile, subproject buildfile and version catalog" do
          expect(file_fetcher_instance.files.map(&:name))
            .to match_array(%w(settings.gradle app/build.gradle gradle/libs.versions.toml))
        end
      end
    end

    context "with kotlin" do
      before do
        stub_content_request("?ref=sha", "contents_kotlin.json")
        stub_content_request("build.gradle.kts?ref=sha", "contents_kotlin_basic_buildfile.json")
        stub_no_content_request("gradle.lockfile?ref=sha")
        stub_request(:get, File.join(url, "settings.gradle.kts?ref=sha"))
          .with(headers: { "Authorization" => "token token" })
          .to_return(status: 404)
      end

      it "fetches the buildfile" do
        expect(file_fetcher_instance.files.count).to eq(1)
        expect(file_fetcher_instance.files.map(&:name))
          .to match_array(%w(build.gradle.kts))
      end

      context "with a settings.gradle.kts" do
        before do
          stub_content_request("?ref=sha", "contents_kotlin_with_settings.json")
          stub_content_request("settings.gradle.kts?ref=sha", "contents_kotlin_simple_settings.json")
          stub_content_request("app/build.gradle.kts?ref=sha", "contents_kotlin_basic_buildfile.json")
          stub_no_content_request("app/gradle.lockfile?ref=sha")
        end

        it "fetches the main buildfile and subproject buildfile" do
          expect(file_fetcher_instance.files.count).to eq(3)
          expect(file_fetcher_instance.files.map(&:name))
            .to match_array(%w(build.gradle.kts settings.gradle.kts app/build.gradle.kts))
        end
      end
    end
  end

  context "with a script plugin" do
    before do
      stub_no_content_request("gradle?ref=sha")
      stub_content_request("?ref=sha", "contents_java.json")
      stub_content_request("build.gradle?ref=sha", "contents_java_buildfile.json")
      stub_content_request("gradle/dependencies.gradle?ref=sha", "contents_java_simple_settings.json")
      stub_no_wrapper_files
    end

    it "fetches the buildfile and the dependencies script" do
      expect(file_fetcher_instance.files.count).to eq(2)
      expect(file_fetcher_instance.files.map(&:name))
        .to match_array(%w(build.gradle gradle/dependencies.gradle))
    end

    context "with version catalog" do
      before do
        stub_content_request("gradle?ref=sha", "content_gradle_toml.json")
        stub_content_request("gradle/libs.versions.toml?ref=sha", "libs_versions_toml.json")
      end

      it "fetches the main buildfile, subproject buildfile and version catalog" do
        expect(file_fetcher_instance.files.map(&:name))
          .to match_array(%w(build.gradle gradle/dependencies.gradle gradle/libs.versions.toml))
      end
    end

    context "when the content can't be found" do
      before do
        stub_content_request("?ref=sha", "contents_java.json")
        stub_request(
          :get,
          File.join(url, "gradle/dependencies.gradle?ref=sha")
        ).with(headers: { "Authorization" => "token token" })
          .to_return(status: 404)

        stub_content_request("gradle?ref=sha", "contents_with_settings.json")
      end

      it "raises a DependencyFileNotFound error" do
        expect { file_fetcher_instance.files }
          .to raise_error(Dependabot::DependencyFileNotFound)
      end
    end

    context "with a subproject" do
      before do
        stub_content_request(
          "?ref=sha",
          "contents_java_with_dependencies.json"
        )
        stub_content_request(
          "app?ref=sha",
          "contents_java_subproject.json"
        )
        stub_content_request(
          "build.gradle?ref=sha",
          "contents_java_basic_buildfile.json"
        )
        stub_content_request(
          "app/build.gradle?ref=sha",
          "contents_java_buildfile_subproject.json"
        )
        stub_content_request(
          "build.dependencies.gradle?ref=sha",
          "contents_java_simple_settings.json"
        )
        stub_content_request(
          "settings.gradle?ref=sha",
          "contents_java_simple_settings.json"
        )
        stub_no_content_request("gradle.lockfile?ref=sha")
        stub_no_content_request("app/gradle.lockfile?ref=sha")
        stub_no_wrapper_files
      end

      it "fetches the main and subproject buildfiles" do
        expect(file_fetcher_instance.files.map(&:name)).to(
          match_array(
            %w(
              build.gradle
              settings.gradle
              app/build.gradle
              build.dependencies.gradle
            )
          )
        )
      end
    end
  end

  context "with no required manifest files" do
    before do
      stub_no_content_request("gradle?ref=sha")
      stub_request(:get, url + "?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: "[]",
          headers: { "content-type" => "application/json" }
        )
      stub_no_wrapper_files
    end

    it "raises dependency file not found" do
      expect { file_fetcher_instance.files }.to raise_error do |error|
        expect(error).to be_a(Dependabot::DependencyFileNotFound)
      end
    end
  end
end
