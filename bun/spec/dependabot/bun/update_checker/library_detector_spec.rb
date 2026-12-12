# typed: strict
# frozen_string_literal: true

require "json"
require "spec_helper"
require "dependabot/bun/update_checker/library_detector"

RSpec.describe Dependabot::Bun::UpdateChecker::LibraryDetector do
  extend T::Sig

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(Dependabot::Bun::UpdateChecker::LibraryDetector) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:detector) do
    described_class.new(
      package_json_file: package_json_file,
      credentials: credentials,
      dependency_files: dependency_files
    )
  end

  sig { returns(T::Hash[String, Object]) }
  let(:manifest_data) do
    { "name" => "@scope/probe", "version" => "1.0.0", "description" => "probe description" }
  end

  sig { returns(Dependabot::DependencyFile) }
  let(:package_json_file) do
    Dependabot::DependencyFile.new(name: "package.json", content: JSON.generate(manifest_data))
  end

  sig { returns(T::Array[Dependabot::Credential]) }
  let(:credentials) { [] }

  sig { returns(T::Array[Dependabot::DependencyFile]) }
  let(:registry_config) { [] }

  sig { returns(T::Array[Dependabot::DependencyFile]) }
  let(:dependency_files) { [package_json_file, *registry_config] }

  sig { returns(String) }
  let(:registry_url) { "https://registry.npmjs.org/@scope%2Fprobe" }
  # rubocop:enable RSpec/ScatteredLet

  describe "#library?" do
    it "matches the package description from npm" do
      stub_request(:get, registry_url).to_return(status: 200, body: "before probe description after")

      expect(detector.library?).to be(true)
    end

    context "with a non-string description and a successful response" do
      sig { returns(T::Hash[String, Object]) }
      let(:manifest_data) do
        { "name" => "@scope/probe", "version" => "1.0.0", "description" => { "private" => true } }
      end

      it "reports the package field without its value" do
        stub_request(:get, registry_url).to_return(status: 200, body: "probe")

        expect { detector.library? }
          .to raise_error(TypeError, /package\.json: description must be a string/) do |error|
            expect(error.message).not_to include("private")
          end
      end
    end

    context "with a non-string description and a missing package" do
      sig { returns(T::Hash[String, Object]) }
      let(:manifest_data) do
        { "name" => "@scope/probe", "version" => "1.0.0", "description" => {} }
      end

      it "returns false without consuming the description" do
        stub_request(:get, registry_url).to_return(status: 404)

        expect(detector.library?).to be(false)
      end
    end

    context "without a version" do
      sig { returns(T::Hash[String, Object]) }
      let(:manifest_data) do
        { "name" => "@scope/probe", "description" => { "private" => true } }
      end

      it "returns false before requesting the registry" do
        expect(detector.library?).to be(false)
      end
    end

    context "with an npm registry in .npmrc" do
      # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:registry_config) do
        [Dependabot::DependencyFile.new(name: ".npmrc", content: "@scope:registry=https://scoped.example/npm/\n")]
      end

      sig { returns(String) }
      let(:registry_url) { "https://scoped.example/npm/@scope%2Fprobe" }
      # rubocop:enable RSpec/ScatteredLet

      it "uses the scoped registry" do
        stub_request(:get, registry_url).to_return(status: 200, body: "probe description")

        expect(detector.library?).to be(true)
      end
    end

    context "with a registry in .yarnrc" do
      sig { returns(T::Array[Dependabot::DependencyFile]) }
      let(:registry_config) do
        [Dependabot::DependencyFile.new(name: ".yarnrc", content: "registry \"https://yarn.example/npm/\"\n")]
      end

      it "continues to use the default npm registry" do
        stub_request(:get, registry_url).to_return(status: 200, body: "probe description")

        expect(detector.library?).to be(true)
      end
    end
  end
end
