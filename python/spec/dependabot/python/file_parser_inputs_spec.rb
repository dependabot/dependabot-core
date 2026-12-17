# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/python/file_parser"

RSpec.describe Dependabot::Python::FileParser do
  extend T::Sig

  sig { returns(Dependabot::Python::FileParser) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:parser) { described_class.new(dependency_files: files, source: nil, options: { requirement_roots: true }) }

  sig { returns(T::Array[Dependabot::DependencyFile]) }
  let(:files) { [Dependabot::DependencyFile.new(name: "requirements.txt", content: "-r child.txt\n-e ./local\n")] }

  it "rejects a project with no supported manifest" do
    expect { described_class.new(dependency_files: [], source: nil) }.to raise_error("Missing required files!")
  end

  describe "#parse" do
    it "identifies missing child file content before invoking the helper" do
      files << Dependabot::DependencyFile.new(name: "child.txt", content: nil)
      expect(Dependabot::SharedHelpers).not_to receive(:run_helper_subprocess)

      expect { parser.parse }.to raise_error(Dependabot::DependencyFileNotParseable, "/child.txt not parseable")
    end

    it "retains child references but passes only the root to the requirements helper" do
      files << Dependabot::DependencyFile.new(name: "child.txt", content: "'./local'\nattrs==1.0\n")
      files << Dependabot::DependencyFile.new(name: "empty.zip", content: nil)
      expect(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
        .with(hash_including(function: "parse_requirements", args: [anything, ["requirements.txt"]])) do
          expect(File.read("requirements.txt")).to eq("-r child.txt\n")
          expect(File.read("child.txt")).to eq("attrs==1.0\n")
          expect(File.binread("empty.zip")).to eq("")
          []
        end

      expect(parser.parse).to be_empty
    end
  end

  describe "#ecosystem" do
    before do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_return("")
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
        .with("pyenv exec python --version").and_return("Python 3.13.0")
    end

    it "falls back to pip when pip-compile is unavailable" do
      files << Dependabot::DependencyFile.new(name: "requirements.in", content: "attrs")
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
        .with("pyenv exec pip-compile --version").and_raise("pip-compile unavailable")
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
        .with("pyenv exec pip --version").and_return("pip 24.1 from /lib")

      manager = parser.ecosystem.package_manager
      expect(manager.name).to eq("pip")
      expect(manager.version.to_s).to eq("24.1")
    end

    it "uses the placeholder for a malformed pip version" do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
        .with("pyenv exec pip --version").and_return("pip 24.1rc1 from /lib")

      expect(parser.ecosystem.package_manager.version.to_s).to eq("0.0")
    end

    it "requires a version when pip returns no output" do
      expect { parser.ecosystem }.to raise_error(TypeError)
    end
  end
end
