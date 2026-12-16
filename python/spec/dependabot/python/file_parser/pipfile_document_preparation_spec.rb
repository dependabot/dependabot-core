# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/python/file_parser/pipfile_document"

RSpec.describe Dependabot::Python::FileParser::PipfileDocument do
  extend T::Sig

  sig { returns(Dependabot::Python::FileParser::PipfileDocument) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:document) { described_class.from_file(file) }

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(Dependabot::DependencyFile) }
  let(:file) { Dependabot::DependencyFile.new(name: "nested/Pipfile", content: TomlRB.dump(data)) }

  sig { returns(T::Hash[String, Object]) }
  let(:data) do
    {
      "source" => [{
        "name" => "private",
        "url" => "https://${AUTH}@example.com/simple",
        "verify_ssl" => false,
        "future" => [1, false]
      }],
      "requires" => { "python_full_version" => "3.12.1" },
      "packages" => { "unused" => false }
    }
  end
  # rubocop:enable RSpec/ScatteredLet

  it "rewrites source URLs while retaining boolean and opaque fields" do
    credential = Dependabot::Credential.new(
      { "type" => "python_index", "index-url" => "https://example.com/simple", "token" => "username:password" }
    )
    content = document.with_sources([credential])
    parsed = TomlRB.parse(content)

    expect(parsed["source"].first).to include(
      "url" => "https://username:password@example.com/simple",
      "verify_ssl" => false,
      "future" => [1, false]
    )
    expect(parsed["source"].map { |source| source["name"] }).to eq(["private"])
    expect(TomlRB.parse(T.must(file.content))).to eq(data)
  end

  it "applies credentials to a matching named source" do
    source_document = described_class.new(
      data: {
        "source" => [{ "name" => "internal", "url" => "https://registry.example/simple" }]
      },
      context: "Pipfile"
    )
    credential = Dependabot::Credential.new(
      "type" => "python_index",
      "index-url" => "https://registry.example/simple",
      "token" => "username:password"
    )

    sources = TomlRB.parse(source_document.with_sources([credential]))["source"]

    expect(sources).to eq(
      [{ "name" => "internal", "url" => "https://username:password@registry.example/simple" }]
    )
  end

  it "matches credentials to named sources using normalized URLs" do
    source_document = described_class.new(
      data: {
        "source" => [{ "name" => "internal", "url" => "https://Private.example.com/simple/" }]
      },
      context: "Pipfile"
    )
    credential = Dependabot::Credential.new(
      "type" => "python_index",
      "index-url" => "https://private.example.com/simple",
      "token" => "username:password"
    )

    sources = TomlRB.parse(source_document.with_sources([credential]))["source"]

    expect(sources).to eq(
      [{ "name" => "internal", "url" => "https://username:password@private.example.com/simple" }]
    )
  end

  it "prefers the matching account for sources on the same endpoint" do
    source_document = described_class.new(
      data: {
        "source" => [
          { "name" => "first", "url" => "https://first:secret@registry.example/simple" },
          { "name" => "second", "url" => "https://second:secret@registry.example/simple" }
        ]
      },
      context: "Pipfile"
    )
    credentials = %w(first second).map do |account|
      Dependabot::Credential.new(
        "type" => "python_index",
        "index-url" => "https://registry.example/simple",
        "token" => "#{account}:secret"
      )
    end

    sources = TomlRB.parse(source_document.with_sources(credentials))["source"]

    expect(sources.map { |source| source["url"] })
      .to eq(%w(https://first:secret@registry.example/simple https://second:secret@registry.example/simple))
  end

  it "retains sources without matching credentials" do
    source_document = described_class.new(
      data: {
        "source" => [{ "name" => "pypi", "url" => "https://pypi.org/simple" }]
      },
      context: "Pipfile"
    )

    sources = TomlRB.parse(source_document.with_sources([]))["source"]

    expect(sources).to eq([{ "name" => "pypi", "url" => "https://pypi.org/simple" }])
  end

  it "propagates the original first-source SSL setting without losing source fields" do
    generated = file.dup
    generated.content = <<~TOML
      [[source]]
      name = "first"
      verify_ssl = true
      future = false
      [[source]]
      name = "second"
    TOML
    content = described_class.from_file(generated).with_source_ssl(document)
    sources = TomlRB.parse(content)["source"]

    expect(sources.map { |source| source["verify_ssl"] }).to eq([false, false])
    expect(sources.first).to include("future" => false)
  end

  context "with a malformed source container" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "source" => 42 } }

    it "reports the container and file through source preparation" do
      expect { document.with_sources([]) }
        .to raise_error(Dependabot::DependencyFileNotParseable, /source.*must be an array/) do |error|
        expect(error.file_path).to eq(file.path)
      end
    end
  end

  context "with a malformed source entry" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "source" => [1] } }

    it "reports the entry and file through source preparation" do
      expect { document.with_sources([]) }
        .to raise_error(Dependabot::DependencyFileNotParseable, /source entry.*must be an object/) do |error|
        expect(error.file_path).to eq(file.path)
      end
    end
  end

  context "with a malformed consumed URL" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "source" => [{ "url" => false }] } }

    it "reports the source URL and file" do
      expect { document.with_sources([]) }
        .to raise_error(Dependabot::DependencyFileNotParseable, /source.url/) do |error|
        expect(error.file_path).to eq(file.path)
      end
    end
  end

  context "without an explicit SSL setting" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "source" => [{ "name" => "default" }] } }

    it "retains the SSL-enabled default" do
      content = document.with_source_ssl(document)

      expect(TomlRB.parse(content)["source"].first["verify_ssl"]).to be(true)
    end
  end

  context "with a malformed consumed SSL value" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "source" => [{ "verify_ssl" => "false" }] } }

    it "reports the selected source field and file" do
      expect { document.with_source_ssl(document) }
        .to raise_error(Dependabot::DependencyFileNotParseable, /verify_ssl/) do |error|
        expect(error.file_path).to eq(file.path)
      end
    end
  end

  context "without original sources" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "requires" => {} } }

    it "keeps the existing resolution-error classification" do
      expect { document.with_source_ssl(document) }
        .to raise_error(Dependabot::DependencyFileNotResolvable, "Unable to resolve pipfile.")
    end
  end

  context "with unrelated malformed sources" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "source" => 42, "requires" => { "python_full_version" => "3.12.1" } } }

    it "changes the Python requirement without consuming source fields" do
      content = document.with_python_requirement("3.13")

      expect(TomlRB.parse(content)).to eq("source" => 42, "requires" => { "python_version" => "3.13" })
    end
  end

  context "with both Python version fields" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "requires" => { "python_full_version" => "3.12.1", "python_version" => "3.12" } } }

    it "removes the full version while retaining the existing major/minor requirement" do
      content = document.with_python_requirement("3.13")

      expect(TomlRB.parse(content)["requires"]).to eq("python_version" => "3.12")
    end
  end

  context "with a malformed retained Python version" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "requires" => { "python_full_version" => "3.12.1", "python_version" => 3.12 } } }

    it "reports the retained field and file before rendering" do
      expect { document.with_python_requirement("3.13") }
        .to raise_error(Dependabot::DependencyFileNotParseable, /requires.python_version.*must be a string/) do |error|
        expect(error.file_path).to eq(file.path)
      end
    end
  end

  context "with a false Python version and a full version" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "requires" => { "python_full_version" => "3.12.1", "python_version" => false } } }

    it "replaces the false value with the supplied fallback" do
      content = document.with_python_requirement("3.13")

      expect(TomlRB.parse(content)["requires"]).to eq("python_version" => "3.13")
    end
  end
end
