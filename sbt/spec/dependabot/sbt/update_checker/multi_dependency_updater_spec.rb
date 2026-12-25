# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/sbt/update_checker/multi_dependency_updater"
require "dependabot/sbt/version"

RSpec.describe Dependabot::Sbt::UpdateChecker::MultiDependencyUpdater do
  let(:updater) do
    described_class.new(
      dependency: dependency,
      dependency_files: dependency_files,
      credentials: [],
      target_version_details: target_version_details
    )
  end

  let(:dependency_files) { [build_sbt] }
  let(:build_sbt) do
    Dependabot::DependencyFile.new(
      name: "build.sbt",
      content: fixture("buildfiles", "shared_val_build.sbt")
    )
  end
  let(:target_version_details) do
    {
      version: Dependabot::Sbt::Version.new("2.1.2"),
      source_url: "https://repo.maven.apache.org/maven2"
    }
  end
  let(:shared_metadata) do
    { property_name: "zioVersion", property_source: "build.sbt", packaging_type: "cross-versioned" }
  end
  let(:dependency) do
    Dependabot::Dependency.new(
      name: "dev.zio:zio_2.13",
      version: "2.1.0",
      requirements: [{
        file: "build.sbt",
        requirement: "2.1.0",
        groups: [],
        source: nil,
        metadata: shared_metadata
      }],
      package_manager: "sbt"
    )
  end

  let(:zio_url) { "https://repo.maven.apache.org/maven2/dev/zio" }
  let(:zio_test_sbt_releases) { fixture("maven_metadata", "zio_test_sbt_2.13.xml") }
  let(:zio_test_sbt_jar_status) { 200 }

  before do
    {
      "zio_2.13" => fixture("maven_metadata", "zio_2.13.xml"),
      "zio-test_2.13" => fixture("maven_metadata", "zio_test_2.13.xml"),
      "zio-test-sbt_2.13" => zio_test_sbt_releases
    }.each do |artifact, body|
      stub_request(:get, "#{zio_url}/#{artifact}/maven-metadata.xml").to_return(status: 200, body: body)
      stub_request(:get, "#{zio_url}/#{artifact}").to_return(status: 404)
      stub_request(:head, "#{zio_url}/#{artifact}/2.1.2/#{artifact}-2.1.2.jar").to_return(status: 200)
    end
    stub_request(:head, "#{zio_url}/zio-test-sbt_2.13/2.1.2/zio-test-sbt_2.13-2.1.2.jar")
      .to_return(status: zio_test_sbt_jar_status)
    stub_request(:head, "#{zio_url}/zio-test-sbt_2.13/2.1.2/zio-test-sbt_2.13-2.1.2.pom")
      .to_return(status: 404)
  end

  describe "#update_possible?" do
    subject { updater.update_possible? }

    it { is_expected.to be(true) }

    it "does not check the dependency being updated again" do
      updater.update_possible?
      expect(WebMock).not_to have_requested(:head, "#{zio_url}/zio_2.13/2.1.2/zio_2.13-2.1.2.jar")
    end

    context "when another dependency using the val has no release at the target version" do
      let(:zio_test_sbt_releases) do
        fixture("maven_metadata", "zio_test_sbt_2.13.xml").gsub(%r{\s*<version>2\.1\.2</version>}, "")
      end

      it { is_expected.to be(false) }
    end

    context "when another dependency lists the target version but its jar is not published" do
      let(:zio_test_sbt_jar_status) { 404 }

      it { is_expected.to be(false) }
    end

    context "without a target version" do
      let(:target_version_details) { nil }

      it { is_expected.to be(false) }
    end
  end

  describe "#updated_dependencies" do
    subject(:updated_dependencies) { updater.updated_dependencies }

    it "updates every dependency that uses the val, and nothing else" do
      expect(updated_dependencies.map(&:name))
        .to contain_exactly("dev.zio:zio_2.13", "dev.zio:zio-test_2.13", "dev.zio:zio-test-sbt_2.13")
    end

    it "moves each dependency to the target version" do
      zio_test = updated_dependencies.find { |dep| dep.name == "dev.zio:zio-test_2.13" }

      expect(zio_test.version).to eq("2.1.2")
      expect(zio_test.previous_version).to eq("2.1.0")
      expect(zio_test.requirements).to eq(
        [{
          file: "build.sbt",
          requirement: "2.1.2",
          groups: [],
          source: { type: "maven_repo", url: "https://repo.maven.apache.org/maven2" },
          metadata: shared_metadata
        }]
      )
    end

    context "when another dependency using the val has no release at the target version" do
      let(:zio_test_sbt_releases) do
        fixture("maven_metadata", "zio_test_sbt_2.13.xml").gsub(%r{\s*<version>2\.1\.2</version>}, "")
      end

      it "raises" do
        expect { updated_dependencies }.to raise_error("Update not possible!")
      end
    end

    context "without a target version" do
      let(:target_version_details) { nil }

      it "raises" do
        expect { updated_dependencies }.to raise_error("Update not possible!")
      end
    end

    context "when a subproject defines its own val with the same name" do
      let(:dependency_files) do
        [
          build_sbt,
          Dependabot::DependencyFile.new(
            name: "core/build.sbt",
            content: fixture("buildfiles", "shared_val_subproject_build.sbt")
          )
        ]
      end

      it "only updates dependencies that use the val from the same file" do
        expect(updated_dependencies.map(&:name))
          .to contain_exactly("dev.zio:zio_2.13", "dev.zio:zio-test_2.13", "dev.zio:zio-test-sbt_2.13")
      end
    end
  end
end
