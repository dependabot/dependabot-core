# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/nuget/requirement"
require "dependabot/nuget/version"

RSpec.describe Dependabot::Nuget::Requirement do
  extend T::Sig

  sig { returns(Dependabot::Nuget::Requirement) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:requirement) { described_class.new(requirement_string) }

  sig { returns(String) }
  let(:requirement_string) { ">=1.0.0" }

  describe ".new" do
    sig { returns(Dependabot::Nuget::Requirement) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
    subject { described_class.new(requirement_string) }

    context "with only a *" do
      sig { returns(String) }
      let(:requirement_string) { "*" }

      it { is_expected.to eq(described_class.new(">= 0")) }
    end

    context "with a *" do
      sig { returns(String) }
      let(:requirement_string) { "1.*" }

      it { is_expected.to eq(described_class.new("~> 1.0")) }

      context "when specifying pre-release versions" do
        sig { returns(String) }
        let(:requirement_string) { "1.1-*" }

        it { is_expected.to eq(described_class.new("~> 1.1-a")) }
      end

      context "when specifying highest version and pre-release versions" do
        sig { returns(String) }
        let(:requirement_string) { "*-*" }

        it { is_expected.to eq(described_class.new(">= 0-a")) }
      end
    end

    context "with a range requirement" do
      sig { returns(String) }
      let(:requirement_string) { "[1.0.0,)" }

      it { is_expected.to eq(Gem::Requirement.new(">= 1.0.0")) }

      context "when a > operator is needed" do
        sig { returns(String) }
        let(:requirement_string) { "(1.0.0,)" }

        it { is_expected.to eq(Gem::Requirement.new("> 1.0.0")) }
      end

      context "when a > and a < operator is needed" do
        sig { returns(String) }
        let(:requirement_string) { "(1.0.0, 2.0.0)" }

        it { is_expected.to eq(Gem::Requirement.new("> 1.0.0", "< 2.0.0")) }
      end

      context "when a >= and a <= operator is needed" do
        sig { returns(String) }
        let(:requirement_string) { "[ 1.0.0,2.0.0 ]" }

        it { is_expected.to eq(Gem::Requirement.new(">= 1.0.0", "<= 2.0.0")) }
      end

      context "when specified in Ruby format" do
        sig { returns(String) }
        let(:requirement_string) { ">= 1.0.0, < 2.0.0" }

        it { is_expected.to eq(Gem::Requirement.new(">= 1.0.0", "< 2.0.0")) }
      end

      context "when an empty string follows a comma" do
        sig { returns(String) }
        let(:requirement_string) { ">= 1.40.0, " }

        it { is_expected.to eq(Gem::Requirement.new(">= 1.40.0")) }
      end

      context "when including a * in the lower bound" do
        sig { returns(String) }
        let(:requirement_string) { "[2.1.*,3.0.0)" }

        it { is_expected.to eq(Gem::Requirement.new(">= 2.1.0", "< 3.0.0")) }
      end

      context "when including a * in the upper bound" do
        sig { returns(String) }
        let(:requirement_string) { "[2.1,3.0.*)" }

        it { is_expected.to eq(Gem::Requirement.new(">= 2.1", "< 3.0.0")) }
      end

      context "with an exact version in square brackets" do
        sig { returns(String) }
        let(:requirement_string) { "[13.0.3]" }

        it { is_expected.to eq(Gem::Requirement.new("= 13.0.3")) }
      end

      context "with whitespace inside an exact version bracket range" do
        sig { returns(String) }
        let(:requirement_string) { "[ 13.0.3 ]" }

        it { is_expected.to eq(Gem::Requirement.new("= 13.0.3")) }
      end

      context "with a pre-release exact version in square brackets" do
        sig { returns(String) }
        let(:requirement_string) { "[13.0.3-beta.1]" }

        it { is_expected.to eq(described_class.new("= 13.0.3-beta.1")) }
      end

      context "with an invalid single-version exclusive range" do
        sig { returns(String) }
        let(:requirement_string) { "(13.0.3)" }

        it "raises a BadRequirementError" do
          expect { described_class.new(requirement_string) }
            .to raise_error(Gem::Requirement::BadRequirementError)
        end
      end

      context "with mismatched single-version range brackets" do
        sig { returns(String) }
        let(:requirement_string) { "[13.0.3)" }

        it "raises a BadRequirementError" do
          expect { described_class.new(requirement_string) }
            .to raise_error(Gem::Requirement::BadRequirementError)
        end
      end

      context "with a wildcard inside an exact version bracket range" do
        sig { returns(String) }
        let(:requirement_string) { "[13.0.*]" }

        it "raises a BadRequirementError" do
          expect { described_class.new(requirement_string) }
            .to raise_error(Gem::Requirement::BadRequirementError)
        end
      end
    end
  end

  describe ".requirements_array" do
    sig { returns(T::Array[Dependabot::Requirement]) }
    subject { described_class.requirements_array(requirement_string) }

    context "with an exact version bracket requirement" do
      sig { returns(String) }
      let(:requirement_string) { "[13.0.3]" }

      it { is_expected.to eq([described_class.new("= 13.0.3")]) }
    end
  end

  describe "#satisfied_by?" do
    context "with an exact version bracket requirement" do
      sig { returns(String) }
      let(:requirement_string) { "[13.0.3]" }

      it "is satisfied by the exact version" do
        expect(requirement).to be_satisfied_by(Dependabot::Nuget::Version.new("13.0.3"))
      end

      it "is not satisfied by a different version" do
        expect(requirement).not_to be_satisfied_by(Dependabot::Nuget::Version.new("13.0.4"))
      end
    end
  end
end
