# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/python/file_parser/python_requirement_parser"
require "dependabot/python/language_version_manager"

RSpec.describe Dependabot::Python::FileParser::PythonRequirementParser do
  it "keeps parsed bounds on either side of an invalid marker" do
    file = Dependabot::DependencyFile.new(name: "requirements.txt", content: <<~TXT)
      a; python_version >= '3.11'
      b; python_version >= 'oops'
      c; python_version < "3.14"
    TXT
    parser = described_class.new(dependency_files: [file])
    manager = Dependabot::Python::LanguageVersionManager.new(python_requirement_parser: parser)

    expect(manager.python_major_minor).to eq("3.11")
    expect(parser.imputed_requirements).to eq(
      [Dependabot::Python::Requirement.new(">=3.11"), Dependabot::Python::Requirement.new("<3.14")]
    )
  end

  it "falls back to the highest installed Python when no version matches the markers" do
    file = Dependabot::DependencyFile.new(name: "requirements.txt", content: "a; python_version < '2.0'")
    parser = described_class.new(dependency_files: [file])
    manager = Dependabot::Python::LanguageVersionManager.new(python_requirement_parser: parser)

    expect(manager.python_requirement_string).to eq("")
    expect(manager.python_version).to eq(Dependabot::Python::Language::PRE_INSTALLED_HIGHEST_VERSION.to_s)
  end

  it "prefers a Pipfile version over inferred requirements" do
    files = [
      Dependabot::DependencyFile.new(name: "Pipfile", content: "[requires]\npython_version = '3.12'"),
      Dependabot::DependencyFile.new(name: "requirements.txt", content: "a; python_version < '3.12'")
    ]
    parser = described_class.new(dependency_files: files)

    expect(Dependabot::Python::LanguageVersionManager.new(python_requirement_parser: parser).python_major_minor)
      .to eq("3.12")
  end
end
