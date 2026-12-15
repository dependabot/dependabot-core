# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/gradle/package/package_details_fetcher"

RSpec.describe Dependabot::Gradle::Package::PackageDetailsFetcher do
  extend T::Sig

  # rubocop:disable RSpec/ScatteredLet -- Keep Sorbet signatures attached to their lets.
  sig { returns(T::Boolean) }
  let(:replaces_base) { true }

  sig { returns(String) }
  let(:private_repo) { "https://registry.example.com/maven" }

  sig { returns(String) }
  let(:plugin_path) { "org/springframework/boot/org.springframework.boot.gradle.plugin" }

  sig { returns(String) }
  let(:plugin_metadata) { fixture("gradle_plugin_metadata", "org_springframework_boot.xml") }

  sig { returns(T::Array[Dependabot::DependencyFile]) }
  let(:dependency_files) do
    [
      Dependabot::DependencyFile.new(
        name: "build.gradle",
        content: fixture("buildfiles", "basic_build.gradle")
      )
    ]
  end

  sig { returns(Dependabot::Dependency) }
  let(:dependency) do
    Dependabot::Dependency.new(
      name: "org.springframework.boot",
      version: "2.0.5.RELEASE",
      requirements: [{
        file: "build.gradle",
        requirement: "2.0.5.RELEASE",
        groups: ["plugins"],
        source: nil
      }],
      package_manager: "gradle"
    )
  end

  sig { returns(Dependabot::Gradle::Package::PackageDetailsFetcher) } # rubocop:disable RSpec/DescribedClass
  let(:fetcher) do
    described_class.new(
      dependency: dependency,
      dependency_files: dependency_files,
      credentials: [
        Dependabot::Credential.new(
          {
            "type" => "maven_repository",
            "url" => "#{private_repo}/",
            "replaces-base" => replaces_base
          }
        )
      ],
      forbidden_urls: [],
      cooldown_options: Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7)
    )
  end
  # rubocop:enable RSpec/ScatteredLet

  before do
    stub_request(:get, "#{private_repo}/#{plugin_path}/maven-metadata.xml")
      .to_return(status: 200, body: plugin_metadata)
    stub_request(:get, "#{private_repo}/#{plugin_path}/").to_return(status: 200, body: "")
    stub_request(:get, "https://plugins.gradle.org/m2/#{plugin_path}/maven-metadata.xml")
      .to_return(status: 200, body: plugin_metadata)
    stub_request(:get, "https://plugins.gradle.org/m2/#{plugin_path}/").to_return(status: 200, body: "")
    stub_request(:get, %r{https://repo\.maven\.apache\.org/}).to_return(status: 404)
  end

  it "fetches plugin versions and release dates only from the replacement registry" do
    versions = fetcher.fetch_available_versions

    expect(versions).not_to be_empty
    expect(versions.map { |version| version[:source_url] }.uniq).to eq([private_repo])
    expect(versions.last).to include(released_at: Time.utc(2019, 4, 4, 5, 30, 33))
    expect(WebMock).to have_requested(:get, "#{private_repo}/#{plugin_path}/maven-metadata.xml").once
    expect(WebMock).to have_requested(:get, "#{private_repo}/#{plugin_path}/").once
    expect(WebMock).not_to have_requested(:any, %r{https://(?:plugins\.gradle\.org|repo\.maven\.apache\.org)/})
  end

  it "does not fall back to the public portal when the plugin is absent from the replacement registry" do
    stub_request(:get, "#{private_repo}/#{plugin_path}/maven-metadata.xml").to_return(status: 404)

    expect(fetcher.fetch_available_versions).to be_empty
    expect(WebMock).not_to have_requested(:any, %r{https://plugins\.gradle\.org/})
  end

  it "surfaces a timeout from the replacement registry instead of returning no versions" do
    stub_request(:get, "#{private_repo}/#{plugin_path}/maven-metadata.xml").to_raise(Excon::Error::Timeout)

    expect { fetcher.fetch_available_versions }.to raise_error(Dependabot::PrivateSourceTimedOut)
  end

  it "surfaces a connection failure from the replacement registry instead of returning no versions" do
    stub_request(:get, "#{private_repo}/#{plugin_path}/maven-metadata.xml")
      .to_raise(Excon::Error::Socket.new(Errno::ECONNREFUSED.new))

    expect { fetcher.fetch_available_versions }.to raise_error(Dependabot::PrivateSourceTimedOut)
  end

  context "with an explicit plugin portal in settings.gradle.kts" do
    sig { returns(T::Array[Dependabot::DependencyFile]) }
    let(:dependency_files) do
      super() + [
        Dependabot::DependencyFile.new(
          name: "settings.gradle.kts",
          content: "pluginManagement {\n  repositories {\n    gradlePluginPortal()\n  }\n}\n"
        )
      ]
    end

    it "keeps the explicit portal available when it has versions absent from the replacement registry" do
      stub_request(:get, "#{private_repo}/#{plugin_path}/maven-metadata.xml").to_return(status: 404)

      versions = fetcher.fetch_available_versions

      expect(versions).not_to be_empty
      expect(versions.map { |version| version[:source_url] }.uniq).to eq(["https://plugins.gradle.org/m2"])
    end
  end

  context "with Google Maven in pluginManagement" do
    sig { returns(T::Array[Dependabot::DependencyFile]) }
    let(:dependency_files) do
      super() + [
        Dependabot::DependencyFile.new(
          name: "settings.gradle.kts",
          content: "pluginManagement {\n  repositories {\n    google()\n  }\n}\n"
        )
      ]
    end

    it "continues with the replacement registry when Google Maven times out" do
      stub_request(:get, "https://maven.google.com/org/springframework/boot/group-index.xml")
        .to_raise(Excon::Error::Timeout)

      versions = fetcher.fetch_available_versions

      expect(versions).not_to be_empty
      expect(versions.map { |version| version[:source_url] }.uniq).to eq([private_repo])
    end

    it "raises when Google Maven times out and the replacement registry has no versions" do
      stub_request(:get, "#{private_repo}/#{plugin_path}/maven-metadata.xml").to_return(status: 404)
      stub_request(:get, "https://maven.google.com/org/springframework/boot/group-index.xml")
        .to_raise(Excon::Error::Timeout)

      expect { fetcher.fetch_available_versions }.to raise_error(Dependabot::PrivateSourceBadResponse)
    end
  end

  context "with a custom repository in pluginManagement" do
    # rubocop:disable RSpec/ScatteredLet -- Keep Sorbet signatures attached to their lets.
    sig { returns(String) }
    let(:internal_repo) { "https://internal.example.com/plugins" }

    sig { returns(T::Array[Dependabot::DependencyFile]) }
    let(:dependency_files) do
      super() + [
        Dependabot::DependencyFile.new(
          name: "settings.gradle.kts",
          content: "pluginManagement {\n  repositories {\n    maven(\"#{internal_repo}\")\n  }\n}\n"
        )
      ]
    end
    # rubocop:enable RSpec/ScatteredLet

    it "raises when the custom repository times out and the replacement registry has no versions" do
      stub_request(:get, "#{private_repo}/#{plugin_path}/maven-metadata.xml").to_return(status: 404)
      stub_request(:get, "#{internal_repo}/#{plugin_path}/maven-metadata.xml").to_raise(Excon::Error::Timeout)

      expect { fetcher.fetch_available_versions }.to raise_error(Dependabot::PrivateSourceBadResponse)
    end
  end

  context "with a plugin declared in an included build" do
    # rubocop:disable RSpec/ScatteredLet -- Keep Sorbet signatures attached to their lets.
    sig { returns(String) }
    let(:internal_repo) { "https://internal.example.com/plugins" }

    sig { returns(T::Array[Dependabot::DependencyFile]) }
    let(:dependency_files) do
      super() + [
        Dependabot::DependencyFile.new(
          name: "settings.gradle.kts",
          content: <<~KOTLIN
            pluginManagement {
              repositories {
                gradlePluginPortal()
              }
            }
            includeBuild("build-logic")
          KOTLIN
        ),
        Dependabot::DependencyFile.new(
          name: "build-logic/settings.gradle.kts",
          content: "pluginManagement {\n  repositories {\n    maven(\"#{internal_repo}\")\n  }\n}\n"
        ),
        Dependabot::DependencyFile.new(
          name: "build-logic/build.gradle.kts",
          content: "plugins {\n  id(\"org.springframework.boot\") version \"2.0.5.RELEASE\"\n}\n"
        )
      ]
    end

    sig { returns(Dependabot::Dependency) }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "org.springframework.boot",
        version: "2.0.5.RELEASE",
        requirements: [{
          file: "build-logic/build.gradle.kts",
          requirement: "2.0.5.RELEASE",
          groups: ["plugins"],
          source: nil
        }],
        package_manager: "gradle"
      )
    end
    # rubocop:enable RSpec/ScatteredLet

    it "queries the included build's pluginManagement repositories" do
      stub_request(:get, "#{private_repo}/#{plugin_path}/maven-metadata.xml").to_return(status: 404)
      stub_request(:get, "#{internal_repo}/#{plugin_path}/maven-metadata.xml")
        .to_return(status: 200, body: plugin_metadata)
      stub_request(:get, "#{internal_repo}/#{plugin_path}/").to_return(status: 200, body: "")

      versions = fetcher.fetch_available_versions

      expect(versions).not_to be_empty
      expect(versions.map { |version| version[:source_url] }.uniq).to eq([internal_repo])
      expect(WebMock).not_to have_requested(:any, %r{https://plugins\.gradle\.org/})
    end
  end

  context "when Google Maven is the replacement registry" do
    sig { returns(String) }
    let(:private_repo) { "https://maven.google.com" }

    it "raises a private source timeout when Google Maven is unavailable" do
      stub_request(:get, "https://maven.google.com/org/springframework/boot/group-index.xml")
        .to_raise(Excon::Error::Timeout)

      expect { fetcher.fetch_available_versions }.to raise_error(Dependabot::PrivateSourceTimedOut)
    end

    it "raises a registry error when Google Maven returns a server error" do
      stub_request(:get, "https://maven.google.com/org/springframework/boot/group-index.xml")
        .to_return(status: 503, body: "Service Unavailable")

      expect { fetcher.fetch_available_versions }.to raise_error(Dependabot::RegistryError)
    end
  end

  context "with a regular dependency" do
    # rubocop:disable RSpec/ScatteredLet -- Keep Sorbet signatures attached to their lets.
    sig { returns(String) }
    let(:dependency_file_name) { "build.gradle" }

    sig { returns(Dependabot::Dependency) }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "com.google.guava:guava",
        version: "23.3-jre",
        requirements: [{ file: dependency_file_name, requirement: "23.3-jre", groups: [], source: nil }],
        package_manager: "gradle"
      )
    end
    # rubocop:enable RSpec/ScatteredLet

    before do
      stub_request(:get, "#{private_repo}/com/google/guava/guava/maven-metadata.xml")
        .to_return(status: 200, body: fixture("maven_central_metadata", "with_release.xml"))
      stub_request(:get, "#{private_repo}/com/google/guava/guava/").to_return(status: 200, body: "")
    end

    it "surfaces a timeout from the replacement registry" do
      stub_request(:get, "#{private_repo}/com/google/guava/guava/maven-metadata.xml")
        .to_raise(Excon::Error::Timeout)

      expect { fetcher.fetch_available_versions }.to raise_error(Dependabot::PrivateSourceTimedOut)
    end

    it "surfaces a connection failure from the replacement registry" do
      stub_request(:get, "#{private_repo}/com/google/guava/guava/maven-metadata.xml")
        .to_raise(Excon::Error::Socket.new(Errno::ECONNREFUSED.new))

      expect { fetcher.fetch_available_versions }.to raise_error(Dependabot::PrivateSourceTimedOut)
    end

    context "when declared in an included build" do
      # rubocop:disable RSpec/ScatteredLet -- Keep Sorbet signatures attached to their lets.
      sig { returns(String) }
      let(:dependency_file_name) { "build-logic/library/build.gradle.kts" }

      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:dependency_files) do
        super() + [
          Dependabot::DependencyFile.new(
            name: "settings.gradle.kts",
            content: <<~KOTLIN
              dependencyResolutionManagement {
                repositories {
                  maven("https://root.example.com")
                }
              }
              includeBuild("build-logic")
            KOTLIN
          ),
          Dependabot::DependencyFile.new(
            name: "build-logic/settings.gradle.kts",
            content: <<~KOTLIN
              dependencyResolutionManagement {
                repositories {
                  maven("https://included.example.com")
                }
              }
            KOTLIN
          ),
          Dependabot::DependencyFile.new(name: dependency_file_name, content: "")
        ]
      end
      # rubocop:enable RSpec/ScatteredLet

      it "uses only the included build's settings repositories" do
        path = "com/google/guava/guava"
        included_repo = "https://included.example.com"
        stub_request(:get, "#{private_repo}/#{path}/maven-metadata.xml").to_return(status: 404)
        stub_request(:get, "#{included_repo}/#{path}/maven-metadata.xml")
          .to_return(status: 200, body: fixture("maven_central_metadata", "with_release.xml"))
        stub_request(:get, "#{included_repo}/#{path}/").to_return(status: 200, body: "")
        stub_request(:get, %r{https://root\.example\.com/}).to_return(status: 404)

        versions = fetcher.fetch_available_versions

        expect(versions).not_to be_empty
        expect(versions.map { |version| version[:source_url] }.uniq).to eq([included_repo])
        expect(WebMock).not_to have_requested(:any, %r{https://root\.example\.com/})
      end
    end

    context "with Google Maven in dependencyResolutionManagement" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:dependency_files) do
        super() + [
          Dependabot::DependencyFile.new(
            name: "settings.gradle.kts",
            content: "dependencyResolutionManagement {\n  repositories {\n    google()\n  }\n}\n"
          )
        ]
      end

      before do
        stub_request(:get, "https://maven.google.com/com/google/guava/group-index.xml")
          .to_raise(Excon::Error::Timeout)
      end

      it "continues with the replacement registry when Google Maven times out" do
        versions = fetcher.fetch_available_versions

        expect(versions).not_to be_empty
        expect(versions.map { |version| version[:source_url] }.uniq).to eq([private_repo])
      end

      it "raises when Google Maven times out and the replacement registry has no versions" do
        stub_request(:get, "#{private_repo}/com/google/guava/guava/maven-metadata.xml").to_return(status: 404)

        expect { fetcher.fetch_available_versions }.to raise_error(Dependabot::PrivateSourceBadResponse)
      end
    end

    context "when Google Maven is the replacement registry" do
      sig { returns(String) }
      let(:private_repo) { "https://maven.google.com" }

      it "surfaces a timeout from Google Maven" do
        stub_request(:get, "https://maven.google.com/com/google/guava/group-index.xml")
          .to_raise(Excon::Error::Timeout)

        expect { fetcher.fetch_available_versions }.to raise_error(Dependabot::PrivateSourceTimedOut)
      end
    end
  end

  it "uses the replacement registry for POM release-date fallback" do
    pom_url = "#{private_repo}/#{plugin_path}/2.0.5.RELEASE/org.springframework.boot.gradle.plugin-2.0.5.RELEASE.pom"
    stub_request(:head, pom_url)
      .to_return(status: 200, headers: { "Last-Modified" => "Mon, 11 May 2026 10:08:43 GMT" })
    release = Dependabot::Package::PackageRelease.new(version: Dependabot::Gradle::Version.new("2.0.5.RELEASE"))

    expect(fetcher.fetch_release_metadata(release: release).released_at).to eq(Time.utc(2026, 5, 11, 10, 8, 43))
    expect(WebMock).to have_requested(:head, pom_url).once
    expect(WebMock).not_to have_requested(:any, %r{https://plugins\.gradle\.org/})
  end

  context "when the registry does not replace the base" do
    sig { returns(T::Boolean) }
    let(:replaces_base) { false }

    it "continues to query the public portal as well as the private registry" do
      versions = fetcher.fetch_available_versions

      expect(versions.map { |version| version[:source_url] }.uniq)
        .to contain_exactly("https://plugins.gradle.org/m2", private_repo)
      expect(WebMock).to have_requested(:get, "https://plugins.gradle.org/m2/#{plugin_path}/maven-metadata.xml").once
    end

    context "with repositories in pluginManagement" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:dependency_files) do
        super() + [
          Dependabot::DependencyFile.new(
            name: "settings.gradle.kts",
            content: "pluginManagement {\n  repositories {\n    google()\n  }\n}\n"
          )
        ]
      end

      it "does not include pluginManagement repositories in the lookup" do
        fetcher.fetch_available_versions

        expect(WebMock).not_to have_requested(:any, %r{https://maven\.google\.com/})
      end
    end
  end

  context "with a Kotlin shorthand plugin" do
    # rubocop:disable RSpec/ScatteredLet -- Keep Sorbet signatures attached to their lets.
    sig { returns(String) }
    let(:plugin_path) { "org/jetbrains/kotlin/jvm/org.jetbrains.kotlin.jvm.gradle.plugin" }

    sig { returns(String) }
    let(:plugin_metadata) { fixture("gradle_plugin_metadata", "org_jetbrains_kotlin_jvm.xml") }

    sig { returns(Dependabot::Dependency) }
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "jvm",
        version: "1.4.10",
        requirements: [{ file: "build.gradle", requirement: "1.4.10", groups: %w(plugins kotlin), source: nil }],
        package_manager: "gradle"
      )
    end
    # rubocop:enable RSpec/ScatteredLet

    it "fetches versions only from the replacement registry" do
      versions = fetcher.fetch_available_versions

      expect(versions).not_to be_empty
      expect(versions.map { |version| version[:source_url] }.uniq).to eq([private_repo])
      expect(WebMock).not_to have_requested(:any, %r{https://plugins\.gradle\.org/})
    end
  end
end
