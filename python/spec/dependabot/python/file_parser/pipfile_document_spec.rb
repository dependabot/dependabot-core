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
  let(:file) { Dependabot::DependencyFile.new(name: "Pipfile", content: content) }

  sig { returns(String) }
  let(:content) do
    <<~TOML
      [packages]
      String_Pin = "  ==1  "
      Table_Pin = { version = "  ==2  " }
      empty_string = ""
      empty_table = { version = "" }
      git = { version = true, git = false }
      path = { version = "==3", path = false }
      disabled = { version = false }
    TOML
  end
  # rubocop:enable RSpec/ScatteredLet

  it "retains names, input forms, and whitespace" do
    entries = document.entries("packages")
    expect(entries.map(&:name)).to eq(%w(String_Pin Table_Pin empty_string empty_table git path disabled))
    expect(entries.take(4).map(&:lookup_version)).to eq(["==1", "  ==2  ", "", ""])
    expect(entries.take(4).map(&:requirement)).to eq(["  ==1  ", "  ==2  ", "*", ""])
  end

  it "distinguishes version presence from source exclusion" do
    entries = document.entries("packages")
    expect(entries.map(&:specifies_version?)).to eq([true, true, true, true, true, true, false])
    expect(entries.map(&:git_or_path?)).to eq([false, false, false, false, true, true, false])
  end

  it "does not normalize trailing slashes in source URL query parameters" do
    source_document = described_class.new(
      data: { "source" => [{ "name" => "renamed", "url" => "https://packages.example/simple?repo=prod" }] },
      context: "Pipfile"
    )

    expect(
      source_document.configured_source_name(
        name: "legacy",
        url: "https://packages.example/simple?repo=prod/"
      )
    ).to be_nil
  end

  it "normalizes path slashes without changing a multiline query" do
    source_document = described_class.new(
      data: { "source" => [{ "name" => "renamed", "url" => "https://packages.example/simplé////?repo=prod\n" }] },
      context: "Pipfile"
    )

    expect(
      source_document.configured_source_name(
        name: "legacy",
        url: "https://packages.example/simplé?repo=prod\n"
      )
    ).to eq("renamed")
  end

  it "prefers an exact URL match when sources differ only by credentials" do
    source_document = described_class.new(
      data: {
        "source" => [
          { "name" => "first", "url" => "https://first:secret@packages.example/simple" },
          { "name" => "second", "url" => "https://second:secret@packages.example/simple" }
        ]
      },
      context: "Pipfile"
    )

    expect(
      source_document.configured_source_name(
        name: "legacy",
        url: "https://second:secret@packages.example/simple"
      )
    ).to eq("second")
  end

  context "with a numeric version" do
    sig { returns(String) }
    let(:content) { "[packages]\nlocal = { version = 123, path = false }\n" }

    it "rejects the version shape at the existing presence check" do
      expect { document.entries("packages").fetch(0).specifies_version? }
        .to raise_error(TypeError, /Pipfile.*version/)
    end
  end

  context "with an empty array section" do
    sig { returns(String) }
    let(:content) { "packages = []" }

    it "retains the empty section result" do
      expect(document.entries("packages")).to eq([])
    end
  end

  context "with invalid TOML" do
    sig { returns(String) }
    let(:content) { "[invalid" }

    it "reports the file path" do
      expect { document }.to raise_error(Dependabot::DependencyFileNotParseable) do |error|
        expect(error.file_name).to eq("Pipfile")
      end
    end
  end
end
