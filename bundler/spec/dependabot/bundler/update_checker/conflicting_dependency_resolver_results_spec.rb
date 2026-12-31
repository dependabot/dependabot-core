# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/bundler/update_checker/conflicting_dependency_resolver"

RSpec.describe Dependabot::Bundler::UpdateChecker::ConflictingDependencyResolver do
  extend T::Sig

  sig { returns(Dependabot::Bundler::UpdateChecker::ConflictingDependencyResolver) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:resolver) do
    described_class.new(
      dependency_files: [
        Dependabot::DependencyFile.new(name: "Gemfile", content: ""),
        Dependabot::DependencyFile.new(name: "Gemfile.lock", content: "BUNDLED WITH\n   2.6.0\n")
      ],
      repo_contents_path: nil,
      credentials: [],
      options: {}
    )
  end

  describe "#conflicting_dependencies" do
    sig { returns(Dependabot::Dependency) }
    let(:target) do
      Dependabot::Dependency.new(name: "demo", version: "1.0", requirements: [], package_manager: "bundler")
    end

    sig { returns(T::Hash[String, String]) }
    def conflict
      { "name" => "parent", "version" => "1.0", "requirement" => "< 2", "explanation" => "parent requires demo < 2" }
    end

    it "rejects a malformed record instead of returning a partial list" do
      allow(Dependabot::Bundler::NativeHelpers).to receive(:run_bundler_subprocess).and_return([conflict, false])

      expect { resolver.conflicting_dependencies(dependency: target, target_version: "2.0") }.to raise_error(
        Dependabot::SharedHelpers::HelperSubprocessFailed, "conflicting_dependencies result[1] must be an object"
      )
    end

    it "requires the explanation returned by Bundler" do
      allow(Dependabot::Bundler::NativeHelpers).to receive(:run_bundler_subprocess)
        .and_return([conflict.except("explanation")])

      expect { resolver.conflicting_dependencies(dependency: target, target_version: "2.0") }.to raise_error(
        Dependabot::SharedHelpers::HelperSubprocessFailed,
        "conflicting_dependencies result[0].explanation must be a string"
      )
    end

    it "reports an invalid version without including the value" do
      allow(Dependabot::Bundler::NativeHelpers).to receive(:run_bundler_subprocess)
        .and_return([conflict.merge("version" => 42)])

      expect { resolver.conflicting_dependencies(dependency: target, target_version: "2.0") }.to raise_error(
        Dependabot::SharedHelpers::HelperSubprocessFailed, "conflicting_dependencies result[0].version must be a string"
      ) do |error|
        expect(error.sentry_context[:fingerprint]).to eq(["conflicting_dependencies"])
        expect(error.error_context).to eq(function: "conflicting_dependencies", fingerprint: "conflicting_dependencies")
      end
    end

    it "keeps each explanation in order, including duplicates" do
      records = [conflict, conflict.merge("explanation" => "another parent requires demo < 2"), conflict]
      allow(Dependabot::Bundler::NativeHelpers).to receive(:run_bundler_subprocess).and_return(records)

      expect(resolver.conflicting_dependencies(dependency: target, target_version: "2.0")).to eq(records)
    end

    it "skips the helper when there is no lockfile" do
      unlocked = described_class.new(dependency_files: [], repo_contents_path: nil, credentials: [], options: {})
      allow(Dependabot::Bundler::NativeHelpers).to receive(:run_bundler_subprocess)

      expect(unlocked.conflicting_dependencies(dependency: target, target_version: "2.0")).to be_empty
      expect(Dependabot::Bundler::NativeHelpers).not_to have_received(:run_bundler_subprocess)
    end
  end

  describe "#inaccessible_git_dependencies" do
    it "parses all URIs before making requests and omits malformed URI text from the error" do
      url = "https://example.org/demo"
      stub_request(:get, url).to_return(status: 200)
      records = [{ "uri" => "org/demo", "auth_uri" => url }, { "uri" => "org/other", "auth_uri" => "not a valid URI" }]
      allow(Dependabot::Bundler::NativeHelpers).to receive(:run_bundler_subprocess).and_return(records)

      expect { resolver.inaccessible_git_dependencies }
        .to raise_error(URI::InvalidURIError, "Invalid git_specs auth_uri") do |error|
          expect(error.cause).to be_nil
        end
      expect(WebMock).not_to have_requested(:get, url)
    end

    it "checks all records before requesting any Git URL" do
      url = "https://example.org/demo"
      stub_request(:get, url).to_return(status: 200)
      records = [{ "uri" => "org/demo", "auth_uri" => url }, { "auth_uri" => "org/other" }]
      allow(Dependabot::Bundler::NativeHelpers).to receive(:run_bundler_subprocess).and_return(records)

      expect { resolver.inaccessible_git_dependencies }.to raise_error(
        Dependabot::SharedHelpers::HelperSubprocessFailed, "git_specs result[1].uri must be a string"
      )
      expect(WebMock).not_to have_requested(:get, url)
    end

    it "reports the failing field without the authenticated URI value" do
      allow(Dependabot::Bundler::NativeHelpers).to receive(:run_bundler_subprocess)
        .and_return([{ "uri" => "org/demo", "auth_uri" => 42 }])

      expect { resolver.inaccessible_git_dependencies }.to raise_error(
        Dependabot::SharedHelpers::HelperSubprocessFailed, "git_specs result[0].auth_uri must be a string"
      ) do |error|
        expect(error.error_class).to eq("TypeError")
        expect(error.sentry_context[:fingerprint]).to eq(["git_specs"])
        expect(error.error_context).to eq(function: "git_specs", fingerprint: "git_specs")
        expect(error.cause).to be_nil
      end
    end
  end
end
