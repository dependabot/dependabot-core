# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/python/requirement_parser"

RSpec.describe Dependabot::Python::RequirementParser do
  describe ".compiled_requirements" do
    it "preserves the matched text and order of repeated requirements with optional hashes" do
      first = <<~TXT.chomp
        My_Pkg==1.0 ; sys_platform == "linux" \\
            --hash=sha256:abc \\
            --hash=sha256:def
      TXT
      entries = described_class.compiled_requirements("# header\n#{first}  # via app\nMy_Pkg==2.0")

      expect(entries.map(&:text)).to eq(["#{first}  ", "My_Pkg==2.0"])
      expect(entries.map(&:name)).to eq(%w(My_Pkg My_Pkg))
      expect(entries.map(&:version)).to eq(%w(1.0 2.0))
      expect(entries.map(&:algorithm)).to eq(["sha256", nil])
      expect(entries.map(&:hashes)).to eq(["--hash=sha256:abc \\\n    --hash=sha256:def", nil])
    end
  end
end
