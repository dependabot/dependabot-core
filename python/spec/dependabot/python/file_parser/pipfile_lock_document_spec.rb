# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "timeout"
require "dependabot/python/file_parser/pipfile_lock_document"

RSpec.describe Dependabot::Python::FileParser::PipfileLockDocument do
  extend T::Sig

  sig { returns(Dependabot::Python::FileParser::PipfileLockDocument) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:document) { described_class.from_file(file) }

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(Dependabot::DependencyFile) }
  let(:file) { Dependabot::DependencyFile.new(name: "Pipfile.lock", content: data.to_json) }
  sig { returns(T::Hash[String, Object]) }
  let(:data) do
    {
      "default" => {
        "String_Pin" => "  ==1  ",
        "table" => { "version" => "  ==2  " },
        "path" => { "version" => 123, "path" => nil },
        "ignored" => [false]
      },
      "develop" => false
    }
  end
  # rubocop:enable RSpec/ScatteredLet

  it "preserves stored names and tolerant enumeration" do
    entries = document.entries("default")
    expect(entries.map(&:name)).to eq(%w(String_Pin table path))
    expect(entries.map(&:lockfile_version)).to eq(["  ==1  ", "  ==2  ", nil])
    expect(document.entries("develop")).to eq([])
  end

  it "strips lookup strings without normalizing stored keys or table versions" do
    expect(document.version_for("default", "String_Pin")).to eq("==1")
    expect(document.version_for("default", "string-pin")).to be_nil
    expect(document.version_for("default", "table")).to eq("  ==2  ")
    expect(document.version_for("default", "ignored")).to be_nil
    expect(document.version_for("develop", "anything")).to be_nil
  end

  it "reads dependency names without decoding unrelated entry values" do
    expect(document.dependency_names("default")).to eq(%w(String_Pin table path ignored))
    expect(document.dependency_names("missing")).to eq([])
  end

  describe "metadata restoration" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(T::Hash[String, Object]) }
    let(:data) do
      {
        "_meta" => {
          "hash" => { "sha256" => "generated", "other" => "kept" },
          "requires" => { "python_version" => "3.15" },
          "sources" => [],
          "pipfile-spec" => 6
        },
        "default" => { "requests" => { "version" => "==2.32.0", "future" => [false] } },
        "future" => { "opaque" => true }
      }
    end

    sig { returns(Dependabot::Python::FileParser::PipfileLockDocument::PreservedMetadata) }
    let(:metadata) do
      original = described_class.new(
        data: {
          "_meta" => {
            "requires" => { "python_version" => "3.10" },
            "sources" => [{ "url" => "https://example.com/${TOKEN}", "verify_ssl" => false, "future" => 1 }]
          }
        },
        context: "Pipfile.lock"
      )
      original.preserved_metadata
    end
    # rubocop:enable RSpec/ScatteredLet

    it "restores selected metadata while preserving generated and unknown fields" do
      content = document.restored_content(metadata: metadata, checksum: "updated")
      parsed = JSON.parse(content)

      expect(parsed["_meta"]).to eq(
        "hash" => { "sha256" => "updated", "other" => "kept" },
        "requires" => metadata.requires,
        "sources" => metadata.sources,
        "pipfile-spec" => 6
      )
      expect(parsed["default"]).to eq(data["default"])
      expect(parsed["future"]).to eq(data["future"])
      expect(content).to end_with("}\n")
      expect(document.preserved_metadata.requires).to eq("python_version" => "3.15")
    end

    it "matches referenced sources by name before using URL fallbacks" do
      original_metadata = described_class.new(
        data: {
          "_meta" => {
            "sources" => [
              { "name" => "a", "url" => "https://example.com/simple" },
              { "name" => "b", "url" => "https://example.com/simple" }
            ]
          }
        },
        context: "Pipfile.lock"
      ).preserved_metadata
      updated_lockfile = described_class.new(
        data: {
          "default" => {
            "first" => { "index" => "a" },
            "second" => { "index" => "b" }
          }
        },
        context: "Pipfile.lock"
      )

      result = document.metadata_with_updated_sources(
        metadata: original_metadata,
        updated_lockfile: updated_lockfile,
        current_sources: [
          { "name" => "a", "url" => "https://example.com/simple" },
          { "name" => "b", "url" => "https://example.com/simple" }
        ]
      )

      expect(result.sources).to eq(original_metadata.sources)
    end

    it "retains sources referenced by custom lockfile categories" do
      original_metadata = described_class.new(
        data: {
          "_meta" => {
            "sources" => [{ "name" => "old", "url" => "https://example.com/simple", "verify_ssl" => true }]
          }
        },
        context: "Pipfile.lock"
      ).preserved_metadata
      updated_lockfile = described_class.new(
        data: {
          "default" => { "package" => { "index" => "renamed" } },
          "docs" => { "doc-tool" => { "index" => "old" } }
        },
        context: "Pipfile.lock"
      )

      result = document.metadata_with_updated_sources(
        metadata: original_metadata,
        updated_lockfile: updated_lockfile,
        current_sources: [
          { "name" => "renamed", "url" => "https://example.com/simple", "verify_ssl" => true }
        ]
      )

      expect(result.sources).to eq(
        [
          { "name" => "old", "url" => "https://example.com/simple", "verify_ssl" => true },
          { "name" => "renamed", "url" => "https://example.com/simple", "verify_ssl" => true }
        ]
      )
    end

    it "does not replace a still-configured source during URL fallback" do
      original_metadata = described_class.new(
        data: {
          "_meta" => {
            "sources" => [
              { "name" => "default", "url" => "https://example.com/simple", "verify_ssl" => true },
              { "name" => "legacy", "url" => "https://example.com/simple", "verify_ssl" => true }
            ]
          }
        },
        context: "Pipfile.lock"
      ).preserved_metadata
      updated_lockfile = described_class.new(
        data: { "docs" => { "doc-tool" => { "index" => "renamed" } } },
        context: "Pipfile.lock"
      )

      result = document.metadata_with_updated_sources(
        metadata: original_metadata,
        updated_lockfile: updated_lockfile,
        current_sources: [
          { "name" => "default", "url" => "https://example.com/simple", "verify_ssl" => true },
          { "name" => "renamed", "url" => "https://example.com/simple", "verify_ssl" => true }
        ]
      )

      expect(result.sources).to eq(
        [
          { "name" => "default", "url" => "https://example.com/simple", "verify_ssl" => true },
          { "name" => "renamed", "url" => "https://example.com/simple", "verify_ssl" => true }
        ]
      )
    end

    it "preserves lockfile source fields omitted from the Pipfile" do
      original_metadata = described_class.new(
        data: {
          "_meta" => {
            "sources" => [{ "name" => "old", "url" => "https://example.com/simple", "verify_ssl" => true }]
          }
        },
        context: "Pipfile.lock"
      ).preserved_metadata
      updated_lockfile = described_class.new(
        data: { "default" => { "package" => { "index" => "renamed" } } },
        context: "Pipfile.lock"
      )

      result = document.metadata_with_updated_sources(
        metadata: original_metadata,
        updated_lockfile: updated_lockfile,
        current_sources: [{ "name" => "renamed", "url" => "https://example.com/simple" }]
      )

      expect(result.sources).to eq(
        [{ "name" => "renamed", "url" => "https://example.com/simple", "verify_ssl" => true }]
      )
    end

    it "uses the URL-based TLS default when a source moves to a new URL" do
      original_metadata = described_class.new(
        data: {
          "_meta" => {
            "sources" => [{ "name" => "internal", "url" => "https://old.example/simple", "verify_ssl" => false }]
          }
        },
        context: "Pipfile.lock"
      ).preserved_metadata
      updated_lockfile = described_class.new(
        data: { "default" => { "package" => { "index" => "internal" } } },
        context: "Pipfile.lock"
      )

      result = document.metadata_with_updated_sources(
        metadata: original_metadata,
        updated_lockfile: updated_lockfile,
        current_sources: [{ "name" => "internal", "url" => "https://new.example/simple" }]
      )

      expect(result.sources).to eq(
        [{ "name" => "internal", "url" => "https://new.example/simple", "verify_ssl" => true }]
      )
    end

    it "sets the URL-based TLS default when appending a renamed source" do
      original_metadata = described_class.new(
        data: {
          "_meta" => {
            "sources" => [{ "name" => "legacy", "url" => "https://old.example/simple", "verify_ssl" => false }]
          }
        },
        context: "Pipfile.lock"
      ).preserved_metadata
      updated_lockfile = described_class.new(
        data: { "default" => { "package" => { "index" => "renamed" } } },
        context: "Pipfile.lock"
      )

      result = document.metadata_with_updated_sources(
        metadata: original_metadata,
        updated_lockfile: updated_lockfile,
        current_sources: [{ "name" => "renamed", "url" => "https://new.example/simple" }]
      )

      expect(result.sources).to eq(
        [
          { "name" => "legacy", "url" => "https://old.example/simple", "verify_ssl" => false },
          { "name" => "renamed", "url" => "https://new.example/simple", "verify_ssl" => true }
        ]
      )
    end

    it "uses the URL-based TLS default for an uppercase HTTPS scheme" do
      original_metadata = described_class.new(
        data: {
          "_meta" => {
            "sources" => [{ "name" => "internal", "url" => "http://old.example/simple", "verify_ssl" => false }]
          }
        },
        context: "Pipfile.lock"
      ).preserved_metadata
      updated_lockfile = described_class.new(
        data: { "default" => { "package" => { "index" => "internal" } } },
        context: "Pipfile.lock"
      )

      result = document.metadata_with_updated_sources(
        metadata: original_metadata,
        updated_lockfile: updated_lockfile,
        current_sources: [{ "name" => "internal", "url" => "HTTPS://new.example/simple" }]
      )

      expect(result.sources).to eq(
        [{ "name" => "internal", "url" => "HTTPS://new.example/simple", "verify_ssl" => true }]
      )
    end

    it "preserves omitted fields when source URLs differ only by normalization" do
      original_metadata = described_class.new(
        data: {
          "_meta" => {
            "sources" => [
              { "name" => "internal", "url" => "https://Private.example.com/simple", "verify_ssl" => false }
            ]
          }
        },
        context: "Pipfile.lock"
      ).preserved_metadata
      updated_lockfile = described_class.new(
        data: { "default" => { "package" => { "index" => "internal" } } },
        context: "Pipfile.lock"
      )

      result = document.metadata_with_updated_sources(
        metadata: original_metadata,
        updated_lockfile: updated_lockfile,
        current_sources: [{ "name" => "internal", "url" => "https://private.example.com/simple/" }]
      )

      expect(result.sources).to eq(
        [
          {
            "name" => "internal",
            "url" => "https://private.example.com/simple/",
            "verify_ssl" => false
          }
        ]
      )
    end

    it "matches renamed sources using normalized URLs" do
      original_metadata = described_class.new(
        data: {
          "_meta" => {
            "sources" => [{ "name" => "legacy", "url" => "HTTPS://PACKAGES.EXAMPLE/simple" }]
          }
        },
        context: "Pipfile.lock"
      ).preserved_metadata
      updated_lockfile = described_class.new(
        data: { "default" => { "package" => { "index" => "renamed" } } },
        context: "Pipfile.lock"
      )

      result = document.metadata_with_updated_sources(
        metadata: original_metadata,
        updated_lockfile: updated_lockfile,
        current_sources: [{ "name" => "renamed", "url" => "https://packages.example/simple/" }]
      )

      expect(result.sources).to eq(
        [{ "name" => "renamed", "url" => "https://packages.example/simple/" }]
      )
    end

    it "retains Pipenv-generated index names for currently configured sources" do
      original_metadata = described_class.new(
        data: {
          "_meta" => {
            "sources" => [
              { "name" => "legacy", "url" => "https://packages.example/simple", "verify_ssl" => true }
            ]
          }
        },
        context: "Pipfile.lock"
      ).preserved_metadata
      updated_lockfile = described_class.new(
        data: {
          "_meta" => {
            "sources" => [
              {
                "name" => "pipenv-generated-index-0",
                "url" => "https://user:password@packages.example/simple",
                "verify_ssl" => true
              }
            ]
          },
          "default" => { "package" => { "index" => "pipenv-generated-index-0" } }
        },
        context: "Pipfile.lock"
      )

      result = document.metadata_with_updated_sources(
        metadata: original_metadata,
        updated_lockfile: updated_lockfile,
        current_sources: [
          { "name" => "internal", "url" => "https://${USER}:${PASS}@packages.example/simple", "verify_ssl" => true }
        ]
      )

      expect(result.sources).to eq(
        [
          {
            "name" => "pipenv-generated-index-0",
            "url" => "https://${USER}:${PASS}@packages.example/simple",
            "verify_ssl" => true
          }
        ]
      )
    end

    it "prefers an exact URL match when restoring a generated source with shared endpoints" do
      original_metadata = described_class.new(
        data: {
          "_meta" => {
            "sources" => [
              { "name" => "legacy", "url" => "https://old.example/simple", "verify_ssl" => true }
            ]
          }
        },
        context: "Pipfile.lock"
      ).preserved_metadata
      updated_lockfile = described_class.new(
        data: {
          "_meta" => {
            "sources" => [
              {
                "name" => "pipenv-generated-index-0",
                "url" => "https://second:secret@packages.example/simple",
                "verify_ssl" => true
              }
            ]
          },
          "default" => { "package" => { "index" => "pipenv-generated-index-0" } }
        },
        context: "Pipfile.lock"
      )

      result = document.metadata_with_updated_sources(
        metadata: original_metadata,
        updated_lockfile: updated_lockfile,
        current_sources: [
          { "name" => "first", "url" => "https://first:secret@packages.example/simple", "verify_ssl" => true },
          { "name" => "second", "url" => "https://second:secret@packages.example/simple", "verify_ssl" => true }
        ]
      )

      expect(result.sources).to eq(
        [
          { "name" => "legacy", "url" => "https://old.example/simple", "verify_ssl" => true },
          { "name" => "pipenv-generated-index-0", "url" => "https://second:secret@packages.example/simple",
            "verify_ssl" => true }
        ]
      )
    end

    it "preserves the matching predecessor fields when renaming a source on a shared endpoint" do
      original_metadata = described_class.new(
        data: {
          "_meta" => {
            "sources" => [
              { "name" => "old-first", "url" => "https://first:secret@packages.example/simple",
                "verify_ssl" => false },
              { "name" => "old-second", "url" => "https://second:secret@packages.example/simple",
                "verify_ssl" => true }
            ]
          }
        },
        context: "Pipfile.lock"
      ).preserved_metadata
      updated_lockfile = described_class.new(
        data: { "default" => { "package" => { "index" => "renamed" } } },
        context: "Pipfile.lock"
      )

      result = document.metadata_with_updated_sources(
        metadata: original_metadata,
        updated_lockfile: updated_lockfile,
        current_sources: [{ "name" => "renamed", "url" => "https://second:secret@packages.example/simple" }]
      )

      expect(result.sources).to eq(
        [
          { "name" => "old-first", "url" => "https://first:secret@packages.example/simple", "verify_ssl" => false },
          { "name" => "renamed", "url" => "https://second:secret@packages.example/simple", "verify_ssl" => true }
        ]
      )
    end

    it "matches renamed sources without slow pattern matching on long index URLs" do
      path = "#{'/' * 100_000}x"
      query = "#{'?a' * 5_000_000}\n"
      original_metadata = described_class.new(
        data: {
          "_meta" => {
            "sources" => [{ "name" => "legacy", "url" => "https://PACKAGES.example/#{path}#{query}" }]
          }
        },
        context: "Pipfile.lock"
      ).preserved_metadata
      updated_lockfile = described_class.new(
        data: { "default" => { "package" => { "index" => "renamed" } } },
        context: "Pipfile.lock"
      )

      result = Timeout.timeout(1) do
        document.metadata_with_updated_sources(
          metadata: original_metadata,
          updated_lockfile: updated_lockfile,
          current_sources: [{ "name" => "renamed", "url" => "https://packages.example/#{path}#{query}" }]
        )
      end

      expect(result.sources).to eq(
        [{ "name" => "renamed", "url" => "https://packages.example/#{path}#{query}" }]
      )
    end

    context "with a malformed generated checksum container" do
      sig { returns(T::Hash[String, Object]) }
      let(:data) { { "_meta" => { "hash" => false } } }

      it "reports the consumed field and file path" do
        expect { document.restored_content(metadata: metadata, checksum: "updated") }
          .to raise_error(Dependabot::DependencyFileNotParseable, /Pipfile\.lock _meta\.hash/)
      end
    end
  end

  context "with malformed metadata" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "_meta" => false } }

    it "reports the metadata field and file path" do
      expect { document.preserved_metadata }
        .to raise_error(Dependabot::DependencyFileNotParseable, /Pipfile\.lock _meta/)
    end
  end

  context "with a scalar entry" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "default" => { "bad" => false } } }

    it "keeps enumeration skips distinct from lookup failures" do
      expect(document.entries("default")).to eq([])
      expect { document.version_for("default", "bad") }.to raise_error(TypeError, /Pipfile.lock.*entry/)
    end
  end

  context "with invalid JSON" do
    sig { returns(Dependabot::DependencyFile) }
    let(:file) { Dependabot::DependencyFile.new(name: "Pipfile.lock", content: "{ invalid") }

    it "reports the file path" do
      expect { document }.to raise_error(Dependabot::DependencyFileNotParseable) do |error|
        expect(error.file_name).to eq("Pipfile.lock")
      end
    end
  end
end
