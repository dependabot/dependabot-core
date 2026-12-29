# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/apm/targets"

RSpec.describe Dependabot::Apm::Targets do
  extend T::Sig

  describe ".declared_in_manifest?" do
    sig { returns(T::Boolean) }
    subject(:declared) { described_class.declared_in_manifest?("#{targets}\ndependencies: {}\n") }

    sig { returns(String) }
    let(:targets) { "name: fixture" }

    context "with a targets list" do
      sig { returns(String) }
      let(:targets) { "targets: [claude, copilot]" }

      it { is_expected.to be(true) }
    end

    context "with no targets" do
      it { is_expected.to be(false) }
    end

    context "with the legacy singular target: all" do
      sig { returns(String) }
      let(:targets) { "target: all" }

      it "is a declaration, because APM install expands it to every target" do
        expect(declared).to be(true)
      end
    end

    context "with targets: [all]" do
      sig { returns(String) }
      let(:targets) { "targets: [all]" }

      it "is not a declaration, because APM folds it into an omitted selection" do
        expect(declared).to be(false)
      end
    end

    context "with targets: [ALL], which APM reads without case" do
      sig { returns(String) }
      let(:targets) { "targets: [ALL]" }

      it { is_expected.to be(false) }
    end

    context "with all beside other names in a targets list" do
      sig { returns(String) }
      let(:targets) { "targets: [all, claude]" }

      it { is_expected.to be(false) }
    end

    context "with all beside other names in a singular target" do
      sig { returns(String) }
      let(:targets) { "target: all, claude" }

      it "is a declaration, so APM install rejects it as it would locally" do
        expect(declared).to be(true)
      end
    end
  end
end
