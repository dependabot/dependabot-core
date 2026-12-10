# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/pub/metadata_finder"
require_common_spec "metadata_finders/shared_examples_for_metadata_finders"
require_common_spec "metadata_finders/shared_examples_for_package_metadata_sources"

RSpec.describe Dependabot::Pub::MetadataFinder do
  let(:finder) do
    described_class.new(dependency: dependency, credentials: credentials)
  end
  let(:credentials) do
    [{
      "type" => "git_source",
      "host" => "github.com",
      "username" => "x-access-token",
      "password" => "token"
    }]
  end
  let(:dependency) do
    Dependabot::Dependency.new(
      name: "retry",
      version: "1.3.0",
      requirements: [{
        file: "pubspec.yaml",
        requirement: "~3.0.0",
        groups: [],
        source: nil
      }],
      package_manager: "pub"
    )
  end

  before do
    stub_request(:get, "https://pub.dev/api/packages/#{dependency.name}").to_return(
      status: 200,
      body: fixture("pub_dev_responses/simple/#{dependency.name}.json"),
      headers: {}
    )
    fixture_name = "another_org_responses/simple/#{dependency.name}.json"
    fixture_file = File.join("spec/fixtures", fixture_name)
    if File.exist?(fixture_file)
      stub_request(:get, "https://another.org/api/packages/#{dependency.name}").to_return(
        status: 200,
        body: fixture(fixture_name),
        headers: {}
      )
    end
  end

  it_behaves_like "a dependency metadata finder"

  describe "#source_url" do
    it "finds the repository" do
      expect(finder.source_url).to eq "https://github.com/google/dart-neats"
    end
  end

  describe "#source_url" do
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "old_protobuf",
        version: "2.0.1",
        requirements: [{
          file: "pubspec.yaml",
          requirement: "~3.0.0",
          groups: [],
          source: nil
        }],
        package_manager: "pub"
      )
    end

    it "falls back to the homepage field" do
      expect(finder.source_url).to eq "https://github.com/dart-lang/protobuf"
    end
  end

  describe "#source_url" do
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "retry",
        version: "1.3.0",
        requirements: [{
          file: "pubspec.yaml",
          requirement: "~3.0.0",
          groups: [],
          source: { "description" => { "name" => "retry", "url" => "https://another.org" }, "type" => "hosted" }
        }],
        package_manager: "pub"
      )
    end

    it "works for alternative hosts" do
      expect(finder.source_url).to eq "https://github.com/another_org/dart-neats"
    end

    context "with a path-prefixed registry URL ending in a slash" do
      before do
        stub_request(:get, "https://another.org/repository/pub/api/packages/#{dependency.name}").to_return(
          status: 200,
          body: fixture("another_org_responses/simple/#{dependency.name}.json"),
          headers: {}
        )
      end

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "retry",
          version: "1.3.0",
          requirements: [{
            file: "pubspec.yaml",
            requirement: "~3.0.0",
            groups: [],
            source: {
              "description" => {
                "name" => "retry",
                "url" => "https://another.org/repository/pub/"
              },
              "type" => "hosted"
            }
          }],
          package_manager: "pub"
        )
      end

      it "uses a single path separator" do
        expect(finder.source_url).to eq "https://github.com/another_org/dart-neats"
      end
    end
  end

  describe "#source_url" do
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "retry",
        version: "1.3.0",
        requirements: [{
          file: "pubspec.yaml",
          requirement: "~3.0.0",
          groups: [],
          source: {
            "type" => "git",
            "description" => {
              "url" => "https://github.com/google/dart-neats",
              "path" => "retry",
              "ref" => "1adc00411d4e1184d248d0147de3348a287f2fea"
            }
          }
        }],
        package_manager: "pub"
      )
    end

    it "works for git dependencies" do
      expect(finder.source_url).to eq "https://github.com/google/dart-neats/tree/HEAD/retry"
    end

    context "with a malformed source description" do
      before do
        dependency.requirements.first[:source]["description"] = "invalid"
      end

      it "raises a type error" do
        expect { finder.source_url }
          .to raise_error(TypeError, "source description must be a hash with string or symbol keys")
      end
    end
  end

  it_behaves_like "a metadata finder with package metadata and manifest sources",
                  package_manager: "pub",
                  dependency_name: "retry",
                  package_metadata_source: {
                    type: "hosted",
                    description: { "name" => "retry", "url" => "https://pub.dev" }
                  },
                  manifest_source: {
                    type: "git",
                    description: {
                      "url" => "https://github.com/example-org/example-package",
                      "ref" => "main",
                      "path" => "."
                    }
                  }
end
