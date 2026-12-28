# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency_file"
require "dependabot/npm_and_yarn/package_manager"
require "dependabot/npm_and_yarn/npm_engines_compatibility"

RSpec.describe Dependabot::NpmAndYarn::NpmEnginesCompatibility do
  describe ".version" do
    def select_version(constraint, selected, node_version, lockfile_name = "package-lock.json")
      lockfile = Dependabot::DependencyFile.new(name: lockfile_name, content: "{}")
      described_class.version(constraint, selected, node_version, lockfile)
    end

    it "keeps a selection that runs on the job's Node.js" do
      expect(select_version(">=9.6.7", "12", "24.15.0")).to eq("12")
    end

    it "narrows a range to the newest npm that runs on the job's Node.js" do
      expect(select_version(">=9.6.7", "12", "18.17.1")).to eq("10")
      expect(select_version(">=9", "12", "18.16.0")).to eq("9")
      expect(select_version(">=10", "12", "20.17.0")).to eq("11")
    end

    it "keeps an exact pin or a range with no npm that runs on the job's Node.js" do
      expect(select_version("12.1.0", "12.1.0", "18.17.1")).to eq("12.1.0")
      expect(select_version(">=12.0.0", "12", "18.17.1")).to eq("12")
    end

    it "keeps the selection when the Node.js version is unknown" do
      expect(select_version(">=9.6.7", "12", nil)).to eq("12")
    end

    it "also caps the selection to an npm that supports npm-shrinkwrap.json" do
      expect(select_version(">=9.6.7", "12", "24.15.0", "npm-shrinkwrap.json")).to eq("11")
      expect(select_version(">=9.6.7", "12", "18.17.1", "npm-shrinkwrap.json")).to eq("10")
    end
  end
end
