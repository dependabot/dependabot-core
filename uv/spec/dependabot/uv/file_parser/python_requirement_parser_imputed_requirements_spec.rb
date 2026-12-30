# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/uv/file_parser/python_requirement_parser"
require "dependabot/uv/language_version_manager"

RSpec.describe Dependabot::Uv::FileParser::PythonRequirementParser do
  it "uses the parsed markers across requirements files and ignores the Pipfile" do
    files = [
      Dependabot::DependencyFile.new(name: "Pipfile", content: "[requires]\npython_version = '3.11'"),
      Dependabot::DependencyFile.new(name: "requirements.txt", content: "a; python_version >= '3.12'"),
      Dependabot::DependencyFile.new(name: "dev.txt", content: "b; python_version < '3.14'")
    ]
    parser = described_class.new(dependency_files: files)
    manager = Dependabot::Uv::LanguageVersionManager.new(python_requirement_parser: parser)

    expect(manager.python_major_minor).to eq("3.12")
    expect(parser.imputed_requirements).to eq(
      [Dependabot::Uv::Requirement.new(">=3.12"), Dependabot::Uv::Requirement.new("<3.14")]
    )
  end
end
