# typed: false
# frozen_string_literal: true

require "spec_helper"
require "dependabot/github_actions/containing_branch_finder"

RSpec.describe Dependabot::GithubActions::ContainingBranchFinder do
  describe ".find" do
    subject(:branch) { described_class.find(sha) }

    let(:sha) { "24c54180a0000000000000000000000000000000" }

    before do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command)
        .with("git branch --remotes --contains #{sha}", any_args)
        .and_return(output)
    end

    context "when no branch contains the commit" do
      let(:output) { "" }

      it { is_expected.to be_nil }
    end

    context "when a single branch contains the commit" do
      let(:output) { "  origin/releases/v3\n" }

      it { is_expected.to eq("releases/v3") }
    end

    context "when the default branch is among several branches" do
      let(:output) { "  origin/HEAD -> origin/main\n  origin/main\n  origin/releases/v3\n" }

      it { is_expected.to eq("main") }
    end

    context "when several branches contain the commit and the default branch is not among them" do
      let(:output) { "  origin/releases/v3\n  origin/mergeback/v3.1-to-a\n  origin/mergeback/v3.1-to-b\n" }

      it "does not raise and returns nil" do
        expect(Dependabot.logger).to receive(:warn).with(/Multiple ambiguous branches/)
        expect(branch).to be_nil
      end
    end
  end
end
