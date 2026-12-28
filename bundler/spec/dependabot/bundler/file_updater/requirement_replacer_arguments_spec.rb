# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/bundler/file_updater/requirement_replacer"

RSpec.describe Dependabot::Bundler::FileUpdater::RequirementReplacer do
  extend T::Sig

  sig { returns(Dependabot::Bundler::FileUpdater::RequirementReplacer) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:replacer) do
    dependency = Dependabot::Dependency.new(name: "demo", version: "2.0", requirements: [], package_manager: "bundler")
    described_class.new(
      dependency: dependency, file_type: :gemfile, updated_requirement: "~> 2.0", insert_if_bare: true
    )
  end

  describe "#rewrite" do
    it "reports a missing gem name" do
      expect { replacer.rewrite("gem") }.to raise_error(TypeError, "Missing argument for gem")
    end

    it "distinguishes an empty array from a bare declaration" do
      expect { replacer.rewrite("gem 'demo', []") }.to raise_error(TypeError, "Expected a requirement literal")
    end

    it "rejects a numeric requirement without printing its value" do
      expect { replacer.rewrite("gem 'demo', 123") }.to raise_error(TypeError, "Expected a requirement literal")
    end

    it "reports a missing closing delimiter for an unquoted symbol" do
      expect { replacer.rewrite("gem 'demo', :latest") }.to raise_error(TypeError, "Expected requirement delimiters")
    end

    it "leaves other declarations alone and inserts before options" do
      content = "gem 'other', []\ngem 'demo', require: false"
      expect(replacer.rewrite(content)).to eq("gem 'other', []\ngem 'demo', \"~> 2.0\", require: false")
    end
  end
end
