# typed: false
# frozen_string_literal: true

require "spec_helper"
require "dependabot/apm/targets"

RSpec.describe Dependabot::Apm::Targets do
  describe ".declared_in_manifest?" do
    subject(:declared) { described_class.declared_in_manifest?("#{targets}\ndependencies: {}\n") }

    context "with a targets list" do
      let(:targets) { "targets: [claude, copilot]" }

      it { is_expected.to be(true) }
    end

    context "with no targets" do
      let(:targets) { "name: fixture" }

      it { is_expected.to be(false) }
    end

    context "with the legacy singular target: all" do
      let(:targets) { "target: all" }

      it "is a declaration, because APM install expands it to every target" do
        expect(declared).to be(true)
      end
    end

    context "with targets: [all]" do
      let(:targets) { "targets: [all]" }

      it "is not a declaration, because APM folds it into an omitted selection" do
        expect(declared).to be(false)
      end
    end

    context "with targets: [ALL], which APM reads without case" do
      let(:targets) { "targets: [ALL]" }

      it { is_expected.to be(false) }
    end

    context "with all beside other names in a targets list" do
      let(:targets) { "targets: [all, claude]" }

      it { is_expected.to be(false) }
    end

    context "with all beside other names in a singular target" do
      let(:targets) { "target: all, claude" }

      it "is a declaration, so APM install rejects it as it would locally" do
        expect(declared).to be(true)
      end
    end
  end
end
