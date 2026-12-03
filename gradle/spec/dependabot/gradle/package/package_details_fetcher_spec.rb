# typed: false
# Sorbet cannot resolve parameterized its examples. https://srb.help/7003
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/gradle/update_checker/version_finder"

RSpec.describe Dependabot::Gradle::Package::PackageDetailsFetcher do
  let(:cooldown_options) { nil }
  let(:packagedetailsfetcher) do
    described_class.new(
      dependency: dependency,
      dependency_files: dependency_files,
      credentials: credentials,
      forbidden_urls: [],
      cooldown_options: cooldown_options
    )
  end
  let(:version_class) { Dependabot::Gradle::Version }
  let(:credentials) { [] }
  let(:ignored_versions) { [] }
  let(:raise_on_ignored) { false }
  let(:security_advisories) { [] }

  let(:dependency) do
    Dependabot::Dependency.new(
      name: dependency_name,
      version: dependency_version,
      requirements: dependency_requirements,
      package_manager: "gradle"
    )
  end
  let(:dependency_files) { [buildfile] }
  let(:buildfile) do
    Dependabot::DependencyFile.new(
      name: "build.gradle",
      content: fixture("buildfiles", buildfile_fixture_name)
    )
  end
  let(:buildfile_fixture_name) { "basic_build.gradle" }

  let(:dependency_requirements) do
    [{ file: "build.gradle", requirement: "23.3-jre", groups: [], source: nil }]
  end
  let(:dependency_name) { "com.google.guava:guava" }
  let(:dependency_version) { "23.3-jre" }

  let(:metadata_base_url) { "https://repo.maven.apache.org/maven2" }
  let(:maven_central_metadata_url) do
    "#{metadata_base_url}/" \
      "com/google/guava/guava/maven-metadata.xml"
  end
  let(:maven_central_releases) do
    fixture("maven_central_metadata", "with_release.xml")
  end

  before do
    stub_request(:get, maven_central_metadata_url)
      .to_return(status: 200, body: maven_central_releases)
  end

  describe "#versions" do
    subject(:versions) { packagedetailsfetcher.fetch_available_versions }

    context "when cooldown_options is nil" do
      it "does not fetch release metadata" do
        expect(packagedetailsfetcher).not_to receive(:release_details)
        packagedetailsfetcher.fetch_available_versions
      end
    end

    context "when cooldown_options is configured" do
      let(:cooldown_options) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7) }

      before do
        stub_request(:get, "https://repo.maven.apache.org/maven2/com/google/guava/guava/")
          .to_return(status: 200, body: "")
      end

      it "fetches release metadata" do
        expect(packagedetailsfetcher).to receive(:release_details).and_call_original
        packagedetailsfetcher.fetch_available_versions
      end
    end

    its(:count) { is_expected.to eq(70) }

    describe "the first version" do
      subject { versions.first }

      its([:version]) { is_expected.to eq(version_class.new("r03")) }

      its([:source_url]) do
        is_expected.to eq("https://repo.maven.apache.org/maven2")
      end
    end

    describe "the last version" do
      subject { versions.last }

      its([:version]) { is_expected.to eq(version_class.new("23.7-rc1-jre")) }

      its([:source_url]) do
        is_expected.to eq("https://repo.maven.apache.org/maven2")
      end
    end

    context "with a replaces-base credential" do
      let(:metadata_base_url) { "https://registry.example.com/maven" }
      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "maven_repository",
              "url" => "https://registry.example.com/maven/",
              "username" => "hello",
              "password" => "world",
              "replaces-base" => true
            }
          )
        ]
      end

      describe "the first version" do
        subject { versions.first }

        its([:source_url]) do
          is_expected.to eq("https://registry.example.com/maven")
        end
      end
    end

    context "with multiple private registry credentials" do
      let(:metadata_base_url) { "https://registry.example.com/maven" }
      let(:mirror_metadata_url) do
        "https://mirror.example.com/maven/" \
          "com/google/guava/guava/maven-metadata.xml"
      end
      let(:credentials) do
        [
          Dependabot::Credential.new(
            {
              "type" => "maven_repository",
              "url" => "https://mirror.example.com/maven////",
              "username" => "hello",
              "password" => "world"
            }
          ),
          Dependabot::Credential.new(
            {
              "type" => "maven_repository",
              "url" => "https://registry.example.com/maven/",
              "username" => "hello",
              "password" => "world",
              "replaces-base" => true
            }
          )
        ]
      end

      before do
        stub_request(:get, mirror_metadata_url).to_return(status: 404)
      end

      it "normalizes the registry URL without changing the configured credential" do
        versions

        expect(a_request(:get, mirror_metadata_url)).to have_been_made.once
        expect(credentials.first["url"]).to eq("https://mirror.example.com/maven////")
      end

      describe "the first version" do
        subject { versions.first }

        its([:source_url]) do
          is_expected.to eq("https://registry.example.com/maven")
        end
      end
    end

    context "with a plugin" do
      let(:dependency_requirements) do
        [{
          file: "build.gradle",
          requirement: "2.0.5.RELEASE",
          groups: ["plugins"],
          source: nil
        }]
      end
      let(:dependency_name) { "org.springframework.boot" }
      let(:dependency_version) { "2.0.5.RELEASE" }

      let(:gradle_plugin_metadata_url) do
        "https://plugins.gradle.org/m2/org/springframework/boot/" \
          "org.springframework.boot.gradle.plugin/maven-metadata.xml"
      end
      let(:gradle_plugin_releases) do
        fixture("gradle_plugin_metadata", "org_springframework_boot.xml")
      end
      let(:maven_metadata_url) do
        "https://repo.maven.apache.org/maven2/org/springframework/boot/" \
          "org.springframework.boot.gradle.plugin/maven-metadata.xml"
      end
      let(:maven_central_html_url) do
        "https://repo.maven.apache.org/maven2/org/springframework/boot/" \
          "org.springframework.boot.gradle.plugin/"
      end
      let(:gradle_plugin_html_url) do
        "https://plugins.gradle.org/m2/org/springframework/boot/" \
          "org.springframework.boot.gradle.plugin/"
      end
      let(:spring_boot_plugin_pom_url) do
        "https://plugins.gradle.org/m2/org/springframework/boot/" \
          "org.springframework.boot.gradle.plugin/2.0.5.RELEASE/" \
          "org.springframework.boot.gradle.plugin-2.0.5.RELEASE.pom"
      end
      let(:fallback_release) do
        Dependabot::Package::PackageRelease.new(
          version: version_class.new("2.0.5.RELEASE"),
          url: "https://plugins.gradle.org/m2"
        )
      end

      before do
        stub_request(:get, gradle_plugin_metadata_url)
          .to_return(status: 200, body: gradle_plugin_releases)
        stub_request(:get, maven_metadata_url).to_return(status: 404)
        # Stub the HTML directory listing request for Maven Central
        stub_request(:get, maven_central_html_url).to_return(status: 404)
      end

      it "populates release_details for the latest version" do
        release_info = packagedetailsfetcher.send(:release_details)
        expect(release_info).to be_a(Hash)
        expect(release_info).to have_key("2.1.4.RELEASE")
        expect(release_info["2.1.4.RELEASE"][:release_date]).to eq(Time.utc(2019, 4, 4, 5, 30, 33))
      end

      it "uses pom last-modified fallback when listing omits release date" do
        stub_request(:get, gradle_plugin_html_url).to_return(
          status: 200,
          body: <<~HTML
            <html>
              <body>
                <a href="2.0.5.RELEASE/" title="2.0.5.RELEASE/"></a>
              </body>
            </html>
          HTML
        )
        stub_request(:head, spring_boot_plugin_pom_url).to_return(
          status: 200,
          headers: { "Last-Modified" => "Mon, 11 May 2026 10:08:43 GMT" }
        )

        hydrated_release = packagedetailsfetcher.fetch_release_metadata(release: fallback_release)

        expect(hydrated_release.released_at).to eq(Time.utc(2026, 5, 11, 10, 8, 43))
      end

      it "returns the original release when a release date is already present" do
        release = Dependabot::Package::PackageRelease.new(
          version: version_class.new("2.0.5.RELEASE"),
          released_at: Time.utc(2026, 5, 10, 9, 0, 0),
          url: "https://plugins.gradle.org/m2"
        )

        hydrated_release = packagedetailsfetcher.fetch_release_metadata(release: release)

        expect(hydrated_release).to equal(release)
        expect(a_request(:head, spring_boot_plugin_pom_url)).not_to have_been_made
      end

      it "does not eagerly populate fallback release dates in version listings" do
        stub_request(:get, gradle_plugin_html_url).to_return(
          status: 200,
          body: <<~HTML
            <html>
              <body>
                <a href="2.0.5.RELEASE/" title="2.0.5.RELEASE/"></a>
              </body>
            </html>
          HTML
        )
        stub_request(:head, spring_boot_plugin_pom_url).to_return(
          status: 200,
          headers: { "Last-Modified" => "Mon, 11 May 2026 10:08:43 GMT" }
        )

        release = versions.find { |v| v[:version].to_s == "2.0.5.RELEASE" }
        expect(release).not_to be_nil
        expect(release[:released_at]).to be_nil
        expect(a_request(:head, spring_boot_plugin_pom_url)).not_to have_been_made
      end

      it "caches fallback lookups per version" do
        stub_request(:get, gradle_plugin_html_url).to_return(
          status: 200,
          body: <<~HTML
            <html>
              <body>
                <a href="2.0.5.RELEASE/" title="2.0.5.RELEASE/"></a>
              </body>
            </html>
          HTML
        )
        stub_request(:head, spring_boot_plugin_pom_url).to_return(
          status: 200,
          headers: { "Last-Modified" => "Mon, 11 May 2026 10:08:43 GMT" }
        )

        2.times do
          packagedetailsfetcher.fetch_release_metadata(release: fallback_release)
        end

        expect(a_request(:head, spring_boot_plugin_pom_url)).to have_been_made.once
      end

      describe "the first version" do
        subject { versions.first }

        its([:version]) do
          is_expected.to eq(version_class.new("1.4.2.RELEASE"))
        end

        its([:source_url]) do
          is_expected.to eq("https://plugins.gradle.org/m2")
        end
      end

      describe "the last version" do
        subject { versions.last }

        its([:version]) do
          is_expected.to eq(version_class.new("2.1.4.RELEASE"))
        end

        its([:source_url]) do
          is_expected.to eq("https://plugins.gradle.org/m2")
        end

        context "without cooldown configured" do
          its([:released_at]) { is_expected.to be_nil }
        end

        context "with cooldown configured" do
          let(:cooldown_options) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7) }

          its([:released_at]) do
            # lastUpdated from fixture: 20190404053033 (2019-04-04 05:30:33 UTC)
            is_expected.to eq(Time.utc(2019, 4, 4, 5, 30, 33))
          end
        end
      end

      context "with a replaces-base Maven registry" do
        let(:private_plugin_metadata_url) do
          "https://registry.example.com/maven/org/springframework/boot/" \
            "org.springframework.boot.gradle.plugin/maven-metadata.xml"
        end
        let(:credentials) do
          [
            Dependabot::Credential.new(
              {
                "type" => "maven_repository",
                "url" => "https://registry.example.com/maven/",
                "username" => "hello",
                "password" => "world",
                "replaces-base" => true
              }
            )
          ]
        end

        before do
          stub_request(:get, private_plugin_metadata_url)
            .to_return(status: 200, body: gradle_plugin_releases)
        end

        it "fetches plugin versions from the private registry without accessing the Plugin Portal" do
          expect(versions.map { |release| release[:source_url] }.uniq)
            .to eq(["https://registry.example.com/maven"])
          expect(a_request(:get, private_plugin_metadata_url)).to have_been_made
          expect(a_request(:any, %r{\Ahttps://plugins\.gradle\.org/})).not_to have_been_made
        end

        context "when plugin metadata is missing from the private registry" do
          before do
            stub_request(:get, private_plugin_metadata_url).to_return(status: 404)
          end

          it "returns no versions without falling back to the Plugin Portal" do
            expect(versions).to be_empty
            expect(a_request(:get, private_plugin_metadata_url)).to have_been_made
            expect(a_request(:any, %r{\Ahttps://plugins\.gradle\.org/})).not_to have_been_made
          end
        end

        context "when pluginManagement declares a private repository" do
          let(:dependency_files) { [buildfile, settings_file] }
          let(:settings_file) do
            Dependabot::DependencyFile.new(
              name: "settings.gradle.kts",
              content: <<~KOTLIN
                pluginManagement {
                  repositories {
                    maven(url = uri("https://plugin-registry.example.com/maven"))
                  }
                }
              KOTLIN
            )
          end
          let(:plugin_management_metadata_url) do
            "https://plugin-registry.example.com/maven/org/springframework/boot/" \
              "org.springframework.boot.gradle.plugin/maven-metadata.xml"
          end

          before do
            stub_request(:get, private_plugin_metadata_url).to_return(status: 404)
            stub_request(:get, plugin_management_metadata_url)
              .to_return(status: 200, body: gradle_plugin_releases)
          end

          it "uses the declared repository without accessing the implicit Plugin Portal" do
            expect(versions.map { |release| release[:source_url] }.uniq)
              .to eq(["https://plugin-registry.example.com/maven"])
            expect(a_request(:get, private_plugin_metadata_url)).to have_been_made
            expect(a_request(:get, plugin_management_metadata_url)).to have_been_made
            expect(a_request(:any, %r{\Ahttps://plugins\.gradle\.org/})).not_to have_been_made
          end
        end

        context "when the plugin is declared in an included build" do
          let(:dependency_files) { [buildfile, root_settings_file, included_buildfile, included_settings_file] }
          let(:dependency_requirements) do
            [{
              file: "included/build.gradle.kts",
              requirement: "2.0.5.RELEASE",
              groups: ["plugins"],
              source: nil
            }]
          end
          let(:root_settings_file) do
            Dependabot::DependencyFile.new(
              name: "settings.gradle.kts",
              content: <<~KOTLIN
                pluginManagement {
                  repositories {
                    gradlePluginPortal()
                  }
                }
              KOTLIN
            )
          end
          let(:included_buildfile) do
            Dependabot::DependencyFile.new(name: "included/build.gradle.kts", content: "")
          end
          let(:included_settings_file) do
            Dependabot::DependencyFile.new(
              name: "included/settings.gradle.kts",
              content: <<~KOTLIN
                pluginManagement {
                  repositories {
                    maven(url = uri("https://included-plugin-registry.example.com/maven"))
                  }
                }
              KOTLIN
            )
          end
          let(:included_plugin_metadata_url) do
            "https://included-plugin-registry.example.com/maven/org/springframework/boot/" \
              "org.springframework.boot.gradle.plugin/maven-metadata.xml"
          end

          before do
            stub_request(:get, private_plugin_metadata_url).to_return(status: 404)
            stub_request(:get, included_plugin_metadata_url)
              .to_return(status: 200, body: gradle_plugin_releases)
            stub_request(:get, gradle_plugin_metadata_url).to_return(status: 404)
          end

          it "uses repositories from the nearest settings file" do
            expect(versions.map { |release| release[:source_url] }.uniq)
              .to eq(["https://included-plugin-registry.example.com/maven"])
            expect(a_request(:get, included_plugin_metadata_url)).to have_been_made
            expect(a_request(:any, %r{\Ahttps://plugins\.gradle\.org/})).not_to have_been_made
          end
        end

        context "when plugin requirements belong to different builds" do
          let(:dependency_files) { [buildfile, root_settings_file, included_buildfile, included_settings_file] }
          let(:dependency_requirements) do
            [
              { file: "build.gradle", requirement: "2.0.5.RELEASE", groups: ["plugins"], source: nil },
              { file: "included/build.gradle.kts", requirement: "2.0.5.RELEASE", groups: ["plugins"], source: nil }
            ]
          end
          let(:root_settings_file) do
            Dependabot::DependencyFile.new(
              name: "settings.gradle.kts",
              content: <<~KOTLIN
                pluginManagement {
                  repositories {
                    maven(url = uri("https://root-plugin-registry.example.com/maven"))
                  }
                }
              KOTLIN
            )
          end
          let(:included_buildfile) do
            Dependabot::DependencyFile.new(
              name: "included/build.gradle.kts",
              content: <<~KOTLIN
                buildscript {
                  repositories {
                    maven(url = uri("https://included-plugin-registry.example.com/maven"))
                  }
                }
              KOTLIN
            )
          end
          let(:included_settings_file) do
            Dependabot::DependencyFile.new(name: "included/settings.gradle.kts", content: "")
          end
          let(:root_plugin_metadata_url) do
            "https://root-plugin-registry.example.com/maven/org/springframework/boot/" \
              "org.springframework.boot.gradle.plugin/maven-metadata.xml"
          end
          let(:included_plugin_metadata_url) do
            "https://included-plugin-registry.example.com/maven/org/springframework/boot/" \
              "org.springframework.boot.gradle.plugin/maven-metadata.xml"
          end

          before do
            stub_request(:get, private_plugin_metadata_url).to_return(status: 404)
            stub_request(:get, root_plugin_metadata_url).to_return(
              status: 200,
              body: "<metadata><versioning><versions><version>2.0.5.RELEASE</version><version>2.0</version>" \
                    "<version>2.1.4.RELEASE</version></versions></versioning></metadata>"
            )
            stub_request(:get, included_plugin_metadata_url).to_return(
              status: 200,
              body: "<metadata><versioning><versions><version>2.0.5.RELEASE</version><version>2.0.0</version>" \
                    "<version>2.2.0.RELEASE</version></versions></versioning></metadata>"
            )
          end

          it "returns only exact versions available in every build" do
            expect(versions.map { |release| release[:version].to_s }.uniq).to eq(["2.0.5.RELEASE"])
            expect(a_request(:get, root_plugin_metadata_url)).to have_been_made
            expect(a_request(:get, included_plugin_metadata_url)).to have_been_made
          end
        end

        context "when a root-imported catalog is stored under an included build" do
          let(:dependency_files) do
            [buildfile, root_settings_file, catalog_file, included_settings_file]
          end
          let(:dependency_requirements) do
            [{
              file: "build-logic/gradle/libs.versions.toml",
              requirement: "2.0.5.RELEASE",
              groups: ["plugins"],
              source: nil
            }]
          end
          let(:root_settings_file) do
            Dependabot::DependencyFile.new(
              name: "settings.gradle.kts",
              content: <<~KOTLIN
                dependencyResolutionManagement {
                  versionCatalogs {
                    create("libs") {
                      from(files("./build-logic/gradle/libs.versions.toml"))
                    }
                  }
                }
                pluginManagement {
                  repositories {
                    maven(url = uri("https://root-plugin-registry.example.com/maven"))
                  }
                }
              KOTLIN
            )
          end
          let(:catalog_file) do
            Dependabot::DependencyFile.new(name: "build-logic/gradle/libs.versions.toml", content: "")
          end
          let(:included_settings_file) do
            Dependabot::DependencyFile.new(
              name: "build-logic/settings.gradle.kts",
              content: <<~KOTLIN
                pluginManagement {
                  repositories {
                    maven(url = uri("https://included-plugin-registry.example.com/maven"))
                  }
                }
              KOTLIN
            )
          end
          let(:root_plugin_metadata_url) do
            "https://root-plugin-registry.example.com/maven/org/springframework/boot/" \
              "org.springframework.boot.gradle.plugin/maven-metadata.xml"
          end
          let(:included_plugin_metadata_url) do
            "https://included-plugin-registry.example.com/maven/org/springframework/boot/" \
              "org.springframework.boot.gradle.plugin/maven-metadata.xml"
          end

          before do
            stub_request(:get, private_plugin_metadata_url).to_return(status: 404)
            stub_request(:get, root_plugin_metadata_url).to_return(
              status: 200,
              body: "<metadata><versioning><versions><version>2.0.5.RELEASE</version>" \
                    "<version>2.1.4.RELEASE</version></versions></versioning></metadata>"
            )
            stub_request(:get, included_plugin_metadata_url).to_return(
              status: 200,
              body: "<metadata><versioning><versions><version>2.0.5.RELEASE</version>" \
                    "<version>2.2.0.RELEASE</version></versions></versioning></metadata>"
            )
          end

          it "uses repositories from every build that imports the catalog" do
            expect(versions.map { |release| release[:version].to_s }.uniq).to eq(["2.0.5.RELEASE"])
            expect(a_request(:get, root_plugin_metadata_url)).to have_been_made
            expect(a_request(:get, included_plugin_metadata_url)).to have_been_made
          end
        end

        context "when pluginManagement explicitly declares the Plugin Portal" do
          let(:dependency_files) { [buildfile, settings_file] }
          let(:settings_file) do
            Dependabot::DependencyFile.new(
              name: "settings.gradle.kts",
              content: <<~KOTLIN
                pluginManagement {
                  repositories {
                    gradlePluginPortal()
                  }
                }
              KOTLIN
            )
          end

          before do
            stub_request(:get, private_plugin_metadata_url).to_return(status: 404)
          end

          it "still accesses the explicitly declared Plugin Portal" do
            expect(versions.map { |release| release[:source_url] }.uniq)
              .to eq(["https://plugins.gradle.org/m2"])
            expect(a_request(:get, private_plugin_metadata_url)).to have_been_made
            expect(a_request(:get, gradle_plugin_metadata_url)).to have_been_made
          end
        end
      end
    end

    context "with a non-plugin dependency" do
      it "does not attempt pom last-modified fallback when release date is missing" do
        release = Dependabot::Package::PackageRelease.new(
          version: version_class.new("23.3-jre"),
          url: "https://repo.maven.apache.org/maven2"
        )

        hydrated_release = packagedetailsfetcher.fetch_release_metadata(release: release)

        expect(hydrated_release.released_at).to be_nil
        expect(WebMock).not_to have_requested(:head, /.*/)
      end
    end

    context "with a kotlin plugin" do
      let(:dependency_requirements) do
        [{
          file: "build.gradle",
          requirement: "1.4.10",
          groups: %w(plugins kotlin),
          source: nil
        }]
      end
      let(:dependency_name) { "jvm" }
      let(:dependency_version) { "1.4.10" }

      let(:gradle_plugin_metadata_url) do
        "https://plugins.gradle.org/m2/org/jetbrains/kotlin/jvm/" \
          "org.jetbrains.kotlin.jvm.gradle.plugin/maven-metadata.xml"
      end
      let(:gradle_plugin_releases) do
        fixture("gradle_plugin_metadata", "org_jetbrains_kotlin_jvm.xml")
      end
      let(:maven_metadata_url) do
        "https://repo.maven.apache.org/maven2/org/jetbrains/kotlin/jvm/" \
          "org.jetbrains.kotlin.jvm.gradle.plugin/maven-metadata.xml"
      end
      let(:maven_central_html_url) do
        "https://repo.maven.apache.org/maven2/org/jetbrains/kotlin/jvm/" \
          "org.jetbrains.kotlin.jvm.gradle.plugin/"
      end

      before do
        stub_request(:get, gradle_plugin_metadata_url)
          .to_return(status: 200, body: gradle_plugin_releases)
        stub_request(:get, maven_metadata_url).to_return(status: 404)
        # Stub the HTML directory listing request for Maven Central
        stub_request(:get, maven_central_html_url).to_return(status: 404)
      end

      describe "the first version" do
        subject { versions.first }

        its([:version]) do
          is_expected.to eq(version_class.new("0.0.1-test-1"))
        end

        its([:source_url]) do
          is_expected.to eq("https://plugins.gradle.org/m2")
        end
      end

      describe "the last version" do
        subject { versions.last }

        its([:version]) do
          is_expected.to eq(version_class.new("1.4.30-M1"))
        end

        its([:source_url]) do
          is_expected.to eq("https://plugins.gradle.org/m2")
        end

        context "without cooldown configured" do
          its([:released_at]) { is_expected.to be_nil }
        end

        context "with cooldown configured" do
          let(:cooldown_options) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7) }

          its([:released_at]) do
            # lastUpdated from fixture: 20201222143435 (2020-12-22 14:34:35 UTC)
            is_expected.to eq(Time.utc(2020, 12, 22, 14, 34, 35))
          end
        end
      end
    end

    context "with a custom repository" do
      let(:buildfile_fixture_name) { "custom_repos_build.gradle" }

      let(:jcenter_metadata_url) do
        "https://jcenter.bintray.com/" \
          "com/google/guava/guava/maven-metadata.xml"
      end

      let(:magnusja_metadata_url) do
        "https://dl.bintray.com/magnusja/maven/" \
          "com/google/guava/guava/maven-metadata.xml"
      end

      let(:google_metadata_url) do
        "https://maven.google.com/" \
          "com/google/guava/group-index.xml"
      end

      before do
        stub_request(:get, jcenter_metadata_url)
          .to_return(status: 404, body: "")
        stub_request(:get, magnusja_metadata_url)
          .to_raise(Excon::Error::Timeout)
        stub_request(:get, google_metadata_url)
          .to_return(
            status: 200,
            body: fixture("google_metadata", "com_google_guava.xml")
          )
      end

      describe "the first version" do
        subject { versions.first }

        its([:version]) { is_expected.to eq(version_class.new("18.0.0")) }
        its([:source_url]) { is_expected.to eq("https://maven.google.com") }
      end

      describe "the last version" do
        subject { versions.last }

        its([:version]) do
          is_expected.to eq(version_class.new("28.0.0-alpha1"))
        end

        its([:source_url]) { is_expected.to eq("https://maven.google.com") }
      end

      context "with a name that can't be an xpath" do
        let(:dependency_name) { "com.google.guava:guava~bad" }
        let(:jcenter_metadata_url) do
          "https://jcenter.bintray.com/" \
            "com/google/guava/guava~bad/maven-metadata.xml"
        end
        let(:magnusja_metadata_url) do
          "https://dl.bintray.com/magnusja/maven/" \
            "com/google/guava/guava~bad/maven-metadata.xml"
        end
        let(:google_metadata_url) do
          "https://maven.google.com/" \
            "com/google/guava/group-index.xml"
        end

        before do
          stub_request(:get, google_metadata_url)
            .to_return(status: 404, body: "")
        end

        it { is_expected.to eq([]) }
      end

      context "when the details come from a non-google repo" do
        before do
          stub_request(:get, jcenter_metadata_url)
            .to_return(
              status: 200,
              body:
                fixture("maven_central_metadata", "with_release.xml")
            )
          stub_request(:get, magnusja_metadata_url)
            .to_raise(Excon::Error::Timeout)
          stub_request(:get, google_metadata_url)
            .to_return(status: 404, body: "")
        end

        describe "the last version" do
          subject { versions.last }

          its([:version]) do
            is_expected.to eq(version_class.new("23.7-rc1-jre"))
          end

          its([:source_url]) do
            is_expected.to eq("https://jcenter.bintray.com")
          end
        end
      end

      context "when the details come from gradle distributions" do
        before do
          stub_request(:get, "https://services.gradle.org/versions/all")
            .to_return(
              status: 200,
              body: fixture("gradle_distributions_metadata", "versions_all.json")
            )
        end

        describe "the last version" do
          subject { versions.last }

          let(:dependency_name) { "gradle-distribution" }
          let(:dependency_version) { "8.5-rc-3" }
          let(:dependency_requirements) do
            [{
              requirement: "8.5-rc-3",
              file: "gradle/wrapper/gradle-wrapper.properties",
              source: {
                type: "gradle-distribution",
                url: "https://services.gradle.org/distributions/gradle-8.5-rc-3-bin.zip"
              },
              groups: []
            }]
          end

          its([:version]) do
            is_expected.to eq(version_class.new("9.0.0"))
          end

          its([:released_at]) do
            is_expected.to eq(Time.new(2025, 7, 31, 16, 35, 12))
          end

          its([:source_url]) do
            is_expected.to eq("https://services.gradle.org")
          end
        end
      end
    end

    context "when fetching from Maven Central raises EOF" do
      context "when EOF is transient" do
        before do
          stub_request(:get, maven_central_metadata_url)
            .to_raise(Excon::Error::Socket.new(EOFError.new)).then
            .to_return(status: 200, body: maven_central_releases)
        end

        it "retries and returns available versions" do
          expect(versions.count).to eq(70)
        end
      end

      context "when EOF is persistent" do
        before do
          stub_request(:get, maven_central_metadata_url)
            .to_raise(Excon::Error::Socket.new(EOFError.new))
        end

        it "raises after exhausting retries" do
          expect { versions }.to raise_error(Excon::Error::Socket)
        end
      end
    end

    context "when Maven Central is rate limited" do
      before do
        stub_request(:get, maven_central_metadata_url)
          .to_return(status: 429, body: "Too Many Requests")
      end

      it "raises a RegistryError instead of returning no versions" do
        expect { versions }.to raise_error(Dependabot::RegistryError) { |e| expect(e.status).to eq(429) }
      end
    end

    context "when Maven Central returns a server error" do
      before do
        stub_request(:get, maven_central_metadata_url)
          .to_return(status: 503, body: "Service Unavailable")
      end

      it "raises a RegistryError instead of returning no versions" do
        expect { versions }.to raise_error(Dependabot::RegistryError) { |e| expect(e.status).to eq(503) }
      end
    end

    context "when Maven Central returns a 404" do
      before do
        stub_request(:get, maven_central_metadata_url).to_return(status: 404, body: "")
      end

      it "returns no versions" do
        expect(versions).to eq([])
      end
    end

    context "when a private repository returns a server error" do
      let(:private_repo) { "https://private.repo.example.com/maven2" }
      let(:credentials) do
        [Dependabot::Credential.new({ "type" => "maven_repository", "url" => private_repo })]
      end
      let(:private_metadata_url) { "#{private_repo}/com/google/guava/guava/maven-metadata.xml" }

      before do
        stub_request(:get, private_metadata_url).to_return(status: 502, body: "Bad Gateway")
      end

      context "when no other repository has versions" do
        before do
          stub_request(:get, maven_central_metadata_url).to_return(status: 404, body: "")
        end

        it "raises PrivateSourceBadResponse" do
          expect { versions }
            .to raise_error(Dependabot::PrivateSourceBadResponse) { |e| expect(e.source).to eq(private_repo) }
        end
      end

      context "when another repository has versions" do
        it "returns the versions from the other repository" do
          expect(versions.count).to eq(70)
        end
      end
    end

    context "when a registry that replaces Maven Central is rate limited" do
      let(:metadata_base_url) { "https://registry.example.com/maven" }
      let(:mirror_metadata_url) { "https://mirror.example.com/maven/com/google/guava/guava/maven-metadata.xml" }
      let(:credentials) do
        [
          Dependabot::Credential.new({ "type" => "maven_repository", "url" => "https://mirror.example.com/maven/" }),
          Dependabot::Credential.new(
            { "type" => "maven_repository", "url" => "https://registry.example.com/maven/", "replaces-base" => true }
          )
        ]
      end

      before do
        stub_request(:get, maven_central_metadata_url).to_return(status: 429, body: "Too Many Requests")
        stub_request(:get, mirror_metadata_url).to_return(status: 200, body: maven_central_releases)
      end

      it "raises a RegistryError even when another repository has versions" do
        expect { versions }.to raise_error(Dependabot::RegistryError) { |e| expect(e.status).to eq(429) }
      end
    end
  end
end
