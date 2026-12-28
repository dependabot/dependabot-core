# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/npm_and_yarn/helpers"

RSpec.describe Dependabot::NpmAndYarn::Helpers do
  describe ".fetch_yarnrc_yml_value" do
    it "uses the default only for missing settings and ignores unrelated values" do
      file = Dependabot::DependencyFile.new(name: ".yarnrc.yml", content: "nodeLinker: false\ncacheFolder: 'my cache'")

      expect(described_class.fetch_yarnrc_yml_value("cacheFolder", "cache", dependency_files: [file])).to eq("my cache")
      expect(described_class.fetch_yarnrc_yml_value("installStatePath", "state", dependency_files: [file]))
        .to eq("state")
    end

    it "reports non-string cache folders with the file and key" do
      %w(42 false null).each do |value|
        file = Dependabot::DependencyFile.new(name: ".yarnrc.yml", directory: "/app", content: "cacheFolder: #{value}")

        expect { described_class.fetch_yarnrc_yml_value("cacheFolder", "cache", dependency_files: [file]) }
          .to raise_error(Dependabot::DependencyFileNotParseable, "cacheFolder must be a string") do |error|
          expect(error.file_path).to eq("/app/.yarnrc.yml")
        end
      end
    end
  end

  it "does not read pnpm exclusions for a disabled release-age gate" do
    manifest = Dependabot::DependencyFile.new(name: "package.json", content: '{"packageManager":"pnpm@12.0.0"}')
    workspace = Dependabot::DependencyFile.new(
      name: "pnpm-workspace.yaml", content: "minimumReleaseAge: 0\nminimumReleaseAgeExclude: false"
    )

    expect(described_class.pnpm_release_age_policies([manifest, workspace])).to be_empty
  end
end
