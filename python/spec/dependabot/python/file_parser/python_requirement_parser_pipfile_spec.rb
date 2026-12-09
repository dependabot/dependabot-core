# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/python/file_parser/python_requirement_parser"

RSpec.describe Dependabot::Python::FileParser::PythonRequirementParser do
  extend T::Sig

  sig { returns(T::Array[String]) }
  subject(:requirements) { described_class.new(dependency_files: [file]).user_specified_requirements }

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(Dependabot::DependencyFile) }
  let(:file) { Dependabot::DependencyFile.new(name: "Pipfile", directory: "/nested", content: TomlRB.dump(data)) }

  sig { returns(T::Hash[String, Object]) }
  let(:data) { { "requires" => 42 } }
  # rubocop:enable RSpec/ScatteredLet

  it "reports a malformed requires table with its file path" do
    expect { requirements }
      .to raise_error(Dependabot::DependencyFileNotParseable, /requires.*object/) do |error|
      expect(error.file_path).to eq(file.path)
    end
  end

  context "with a malformed selected version" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "requires" => { "python_version" => 42 } } }

    it "reports the selected field and file path" do
      expect { requirements }
        .to raise_error(Dependabot::DependencyFileNotParseable, /requires.python_version/) do |error|
        expect(error.file_path).to eq(file.path)
      end
    end
  end

  context "with unrelated source fields" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "requires" => { "python_version" => "3.12" }, "source" => 42 } }

    it "reads the requirement without consuming sources" do
      expect(requirements).to eq(["3.12"])
    end
  end

  context "with a false full version and a valid fallback" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "requires" => { "python_full_version" => false, "python_version" => "3.12" } } }

    it "retains the existing fallback selection" do
      expect(requirements).to eq(["3.12"])
    end
  end

  context "with both version fields" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "requires" => { "python_full_version" => "3.12.1", "python_version" => "3.11" } } }

    it "keeps the full version's priority" do
      expect(requirements).to eq(["3.12.1"])
    end
  end

  context "with a valid full version and a malformed unused minor version" do
    sig { returns(T::Hash[String, Object]) }
    let(:data) { { "requires" => { "python_full_version" => "3.12.1", "python_version" => 3.12 } } }

    it "reads the selected full version without consuming the minor version" do
      expect(requirements).to eq(["3.12.1"])
    end
  end
end
