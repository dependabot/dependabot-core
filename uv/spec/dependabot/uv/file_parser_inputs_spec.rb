# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/uv/file_parser"

RSpec.describe Dependabot::Uv::FileParser do
  extend T::Sig

  sig { returns(Dependabot::Uv::FileParser) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:parser) { described_class.new(dependency_files: files, source: nil) }

  sig { returns(T::Array[Dependabot::DependencyFile]) }
  let(:files) { [Dependabot::DependencyFile.new(name: "requirements.txt", content: "attrs==1.0\n")] }

  describe "#parse" do
    it "identifies a missing text file before invoking the requirements helper" do
      files << Dependabot::DependencyFile.new(name: "nested/constraints.txt", content: nil, support_file: true)
      expect(Dependabot::SharedHelpers).not_to receive(:run_helper_subprocess)

      expect { parser.parse }
        .to raise_error(Dependabot::DependencyFileNotParseable, "/nested/constraints.txt not parseable")
    end

    it "filters local requirements without filtering archive bytes or writing unrelated support files" do
      files.fetch(0).content = "./local[extra]\n-e ./editable\nattrs==1.0\r\n"
      files << Dependabot::DependencyFile.new(name: "demo.whl", content: ".bin\n-e raw\n")
      files << Dependabot::DependencyFile.new(name: "LICENSE.txt", content: "License text.", support_file: true)

      expect(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
        .with(hash_including(function: "parse_requirements")) do
          expect(File.binread("requirements.txt")).to eq("attrs==1.0\r\n")
          expect(File.binread("demo.whl")).to eq(".bin\n-e raw\n")
          expect(File).not_to exist("LICENSE.txt")
          []
        end

      expect(parser.parse).to be_empty
    end
  end

  describe "#ecosystem" do
    it "extracts the numeric version from uv output" do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
        .with("pyenv exec uv --version").and_return("uv 0.10.2rc1")
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
        .with("pyenv exec python --version").and_return("Python 3.13.0")

      expect(parser.ecosystem.package_manager.version.to_s).to eq("0.10.2")
    end

    it "requires a version when uv reports no digits" do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
        .with("pyenv exec uv --version").and_return("unknown")

      expect { parser.ecosystem }.to raise_error(TypeError, /nil/)
    end
  end
end
