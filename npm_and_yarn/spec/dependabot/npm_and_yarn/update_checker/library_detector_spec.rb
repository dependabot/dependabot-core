# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency_file"
require "dependabot/npm_and_yarn/update_checker/library_detector"

RSpec.describe Dependabot::NpmAndYarn::UpdateChecker::LibraryDetector do
  extend T::Sig

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(Dependabot::NpmAndYarn::UpdateChecker::LibraryDetector) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:finder) do
    described_class.new(
      package_json_file: package_json_file,
      credentials: credentials,
      dependency_files: dependency_files
    )
  end

  sig { returns(String) }
  let(:project_name) { "npm8/library" }

  sig { returns(Dependabot::DependencyFile) }
  let(:package_json_file) do
    T.must(dependency_files.find { |file| file.name == "package.json" })
  end

  sig { returns(T::Array[Dependabot::Credential]) }
  let(:credentials) { [] }

  sig { returns(T::Array[Dependabot::DependencyFile]) }
  let(:dependency_files) { project_dependency_files(project_name) }

  sig { returns(String) }
  let(:body) { fixture("npm_responses", "etag.json") }
  # rubocop:enable RSpec/ScatteredLet

  describe "library?" do
    sig { returns(T::Boolean) }
    subject { finder.library? }

    context "with private set to true" do
      sig { returns(String) }
      let(:project_name) { "npm8/workspaces" }

      it { is_expected.to be(false) }
    end

    context "with no version" do
      sig { returns(String) }
      let(:project_name) { "npm8/app_no_version" }

      it { is_expected.to be(false) }
    end

    context "with {{ }} in the name" do
      sig { returns(String) }
      let(:project_name) { "npm8/simple" }

      it { is_expected.to be(false) }
    end

    context "with space in the name" do
      sig { returns(String) }
      let(:project_name) { "npm8/package_with_space_in_name" }

      it { is_expected.to be(false) }
    end

    context "with a library package.json" do
      context "with a malformed description and a successful registry response" do
        # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
        sig { returns(Dependabot::DependencyFile) }
        let(:package_json_file) do
          Dependabot::DependencyFile.new(
            name: "package.json",
            content: {
              name: "@scope/probe",
              version: "1.0.0",
              description: { do_not_include_in_error: true }
            }.to_json
          )
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        let(:dependency_files) { [package_json_file] }
        # rubocop:enable RSpec/ScatteredLet

        before do
          stub_request(:get, "https://registry.npmjs.org/@scope%2Fprobe")
            .to_return(status: 200, body: "probe")
        end

        it "reports the manifest field without including its value" do
          expect { finder.library? }
            .to raise_error(TypeError, /package\.json: description must be a string/) do |error|
              expect(error.message).not_to include("do_not_include_in_error")
            end
        end
      end

      context "with a malformed description and a missing registry response" do
        # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
        sig { returns(Dependabot::DependencyFile) }
        let(:package_json_file) do
          Dependabot::DependencyFile.new(
            name: "package.json",
            content: { name: "@scope/probe", version: "1.0.0", description: {} }.to_json
          )
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        let(:dependency_files) { [package_json_file] }
        # rubocop:enable RSpec/ScatteredLet

        before do
          stub_request(:get, "https://registry.npmjs.org/@scope%2Fprobe")
            .to_return(status: 404)
        end

        it { is_expected.to be(false) }
      end

      context "with a malformed name and a private manifest" do
        # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
        sig { returns(Dependabot::DependencyFile) }
        let(:package_json_file) do
          Dependabot::DependencyFile.new(
            name: "package.json",
            content: { name: {}, private: true, version: "1.0.0" }.to_json
          )
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        let(:dependency_files) { [package_json_file] }
        # rubocop:enable RSpec/ScatteredLet

        it "rejects the name before checking the private flag" do
          expect { finder.library? }
            .to raise_error(TypeError, /package\.json: name must be a string/)
        end
      end

      context "when dependency is not listed on npm" do
        before do
          stub_request(:get, "https://registry.npmjs.org/etag")
            .to_return(status: 404)
        end

        it { is_expected.to be(false) }
      end

      context "when dependency is listed on npm" do
        before do
          stub_request(:get, "https://registry.npmjs.org/etag")
            .to_return(status: 200, body: body)
        end

        context "with a description that matches" do
          it { is_expected.to be(true) }
        end

        context "with a description that doesn't match" do
          sig { returns(String) }
          let(:body) { fixture("npm_responses", "is_number.json") }

          it { is_expected.to be(false) }
        end
      end
    end

    context "with a custom global registry" do
      sig { returns(String) }
      let(:project_name) { "npm8/library_with_global_registry" }

      context "when dependency is not listed in registry" do
        before do
          stub_request(:get, "http://example.com/dependabot/etag")
            .to_return(status: 404)
        end

        it { is_expected.to be(false) }
      end

      context "when dependency is listed on registry" do
        before do
          stub_request(:get, "http://example.com/dependabot/etag")
            .to_return(status: 200, body: body)
        end

        context "with a description that matches" do
          it { is_expected.to be(true) }
        end

        context "with a description that doesn't match" do
          sig { returns(String) }
          let(:body) { fixture("npm_responses", "is_number.json") }

          it { is_expected.to be(false) }
        end
      end
    end

    context "with a custom scoped registry" do
      sig { returns(String) }
      let(:project_name) { "npm8/library_with_scoped_registry" }

      context "when dependency is not listed in registry" do
        before do
          stub_request(:get, "http://example.com/dependabot/@dependabot%2Fetag")
            .to_return(status: 404)
        end

        it { is_expected.to be(false) }
      end

      context "when dependency is listed on registry" do
        before do
          stub_request(:get, "http://example.com/dependabot/@dependabot%2Fetag")
            .to_return(status: 200, body: body)
        end

        context "with a description that matches" do
          it { is_expected.to be(true) }
        end

        context "with a description that doesn't match" do
          sig { returns(String) }
          let(:body) { fixture("npm_responses", "is_number.json") }

          it { is_expected.to be(false) }
        end
      end
    end
  end
end
