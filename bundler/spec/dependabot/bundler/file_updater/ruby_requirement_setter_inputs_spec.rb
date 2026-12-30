# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency_file"
require "dependabot/bundler/file_updater/ruby_requirement_setter"

RSpec.describe Dependabot::Bundler::FileUpdater::RubyRequirementSetter do
  extend T::Sig

  sig { returns(Dependabot::Bundler::FileUpdater::RubyRequirementSetter) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:setter) do
    gemspec = Dependabot::DependencyFile.new(name: "example.gemspec", content: gemspec_content)
    described_class.new(gemspec: gemspec)
  end

  sig { returns(String) }
  let(:gemspec_content) { "spec.required_ruby_version = '>= 3.2'" }

  describe "#rewrite" do
    it "reports a ruby declaration without a version" do
      expect { setter.rewrite("ruby") }.to raise_error(TypeError, "Missing argument for ruby")
    end

    it "replaces a file-based version in a source block without changing the other arguments" do
      content = "source 'local' do\n  ruby file: '.ruby-version'\n  gem 'demo'\nend"
      expect(setter.rewrite(content)).to eq("source 'local' do\n  ruby '3.2.11'\n  gem 'demo'\nend")
    end

    context "with a non-string element in a requirement array" do
      sig { returns(String) }
      let(:gemspec_content) { "spec.required_ruby_version = ['>= 3.2', 42]" }

      it "identifies the invalid element without exposing its value" do
        expect { setter.rewrite("") }.to raise_error(TypeError, "required_ruby_version[1] must be a string")
      end
    end

    context "with a malformed version string" do
      sig { returns(String) }
      let(:gemspec_content) { "spec.required_ruby_version = 'not-a-version'" }

      it "propagates the requirement error" do
        expect { setter.rewrite("") }.to raise_error(Gem::Requirement::BadRequirementError)
      end
    end
  end
end
