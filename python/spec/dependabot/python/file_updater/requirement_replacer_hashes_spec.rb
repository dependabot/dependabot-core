# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/python/file_updater/requirement_replacer"

RSpec.describe Dependabot::Python::FileUpdater::RequirementReplacer do
  extend T::Sig

  sig { returns(String) }
  subject(:updated_content) { replacer.updated_content }

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(Dependabot::Python::FileUpdater::RequirementReplacer) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  let(:replacer) do
    described_class.new(
      content: "example==1.0.0 --hash=sha256:0123abcd\n",
      dependency_name: "example",
      old_requirement: "==1.0.0",
      new_requirement: "==2.0.0",
      new_hash_version: "2.0.0"
    )
  end

  sig { returns(Object) }
  let(:result) { [{ "hash" => "abcd1234", "unused" => false }] }
  # rubocop:enable RSpec/ScatteredLet

  before do
    allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
      .with(hash_including(function: "get_dependency_hash")).and_return(result)
  end

  it "uses decoded hashes without interpreting unrelated fields" do
    expect(updated_content).to eq("example==2.0.0 --hash=sha256:abcd1234\n")
  end

  context "with an empty digest" do
    sig { returns(Object) }
    let(:result) { [{ "hash" => "" }] }

    it "rejects the empty digest" do
      expect { updated_content }
        .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, /hash.*non-empty hexadecimal/)
    end
  end

  context "with a non-hexadecimal digest" do
    sig { returns(Object) }
    let(:result) { [{ "hash" => "not-a-digest" }] }

    it "rejects the non-hexadecimal digest" do
      expect { updated_content }
        .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, /hash.*non-empty hexadecimal/)
    end
  end

  context "with a trailing newline in the digest" do
    sig { returns(Object) }
    let(:result) { [{ "hash" => "abcd\n" }] }

    it "rejects the trailing newline" do
      expect { updated_content }
        .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, /hash.*non-empty hexadecimal/)
    end
  end

  context "with an embedded newline in the digest" do
    sig { returns(Object) }
    let(:result) { [{ "hash" => "abcd\n# unexpected-line" }] }

    it "rejects the embedded newline" do
      expect { updated_content }
        .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, /hash.*non-empty hexadecimal/)
    end
  end

  context "with uppercase hexadecimal digits" do
    sig { returns(Object) }
    let(:result) { [{ "hash" => "ABCD1234" }] }

    it "keeps the digest unchanged" do
      expect(updated_content).to eq("example==2.0.0 --hash=sha256:ABCD1234\n")
    end
  end

  context "with a malformed hash value" do
    sig { returns(Object) }
    let(:result) { [{ "hash" => false }] }

    it "reports a helper protocol error instead of writing an invalid hash" do
      expect { updated_content }
        .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, /get_dependency_hash.*hash/) do |error|
        expect(error.error_context).to include(function: "get_dependency_hash")
        expect(error.sentry_context[:fingerprint]).to eq(["get_dependency_hash"])
      end
    end
  end

  context "with a malformed result entry" do
    sig { returns(Object) }
    let(:result) { [42] }

    it "reports a helper protocol error" do
      expect { updated_content }
        .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, /get_dependency_hash.*object/)
    end
  end

  context "with a malformed result root" do
    sig { returns(Object) }
    let(:result) { false }

    it "does not classify malformed output as an unavailable package" do
      expect { updated_content }
        .to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, /get_dependency_hash.*array/)
    end
  end

  context "with an unavailable index" do
    sig { returns(Object) }
    let(:result) { nil }

    it "keeps the existing resolution failure" do
      expect { updated_content }
        .to raise_error(Dependabot::DependencyFileNotResolvable, /Unable to find hashes/)
    end
  end

  context "with an empty result" do
    sig { returns(Object) }
    let(:result) { [] }

    it "preserves the first-array-result policy" do
      expect(updated_content).to eq("example==2.0.0 \n")
    end
  end

  context "with multiple indexes" do
    sig { returns(Dependabot::Python::FileUpdater::RequirementReplacer) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
    let(:replacer) do
      described_class.new(
        content: "example==1.0.0 --hash=sha256:0123abcd\n",
        dependency_name: "example",
        old_requirement: "==1.0.0",
        new_requirement: "==2.0.0",
        new_hash_version: "2.0.0",
        index_urls: [nil, "https://second.example/simple"]
      )
    end

    it "falls through a nil response to the next index" do
      allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
        .with(hash_including(function: "get_dependency_hash"))
        .and_return(nil, [{ "hash" => "a" * 64 }])

      expect(updated_content).to include("--hash=sha256:#{'a' * 64}")
      expect(Dependabot::SharedHelpers).to have_received(:run_helper_subprocess)
        .with(hash_including(function: "get_dependency_hash")).twice
      expect(Dependabot::SharedHelpers).to have_received(:run_helper_subprocess)
        .with(hash_including(args: %w(example 2.0.0 sha256 https://second.example/simple))).once
    end

    it "stops at an empty first array without querying the next index" do
      allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
        .with(hash_including(function: "get_dependency_hash"))
        .and_return([], [{ "hash" => "a" * 64 }])

      expect(updated_content).to eq("example==2.0.0 \n")
      expect(Dependabot::SharedHelpers).to have_received(:run_helper_subprocess)
        .with(hash_including(function: "get_dependency_hash")).once
    end

    it "stops at a valid first array without querying the next index" do
      allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
        .with(hash_including(function: "get_dependency_hash"))
        .and_return([{ "hash" => "a" * 64 }], [{ "hash" => "b" * 64 }])

      expect(updated_content).to include("--hash=sha256:#{'a' * 64}")
      expect(Dependabot::SharedHelpers).to have_received(:run_helper_subprocess)
        .with(hash_including(function: "get_dependency_hash")).once
    end
  end
end
