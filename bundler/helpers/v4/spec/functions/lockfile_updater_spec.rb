# typed: false
# frozen_string_literal: true

require "native_spec_helper"
require "shared_contexts"

RSpec.describe Functions::LockfileUpdater do
  subject(:updated_lockfile) do
    in_tmp_folder do
      described_class.new(
        gemfile_name: "Gemfile",
        lockfile_name: "Gemfile.lock",
        dependencies: [dependency]
      ).run
    end
  end

  include_context "when in a temporary bundler directory"
  include_context "when stubbing rubygems compact index"

  before do
    in_tmp_folder do |dir|
      Functions.set_bundler_flags_and_credentials(dir: dir, credentials: [])
    end
  end

  let(:dependency) do
    {
      "name" => "platform_native_gem",
      "version" => "1.1.0",
      "requirements" => [{
        "file" => "Gemfile",
        "requirement" => "~> 1.0",
        "groups" => [],
        "source" => nil
      }]
    }
  end

  context "when the lockfile has specific platforms but not the generic ruby platform" do
    let(:project_name) { "platform_specific_gem_without_ruby" }

    it "updates only the existing platform variants" do
      expect(updated_lockfile).to include("platform_native_gem (1.1.0-aarch64-linux-gnu)")
      expect(updated_lockfile).to include("platform_native_gem (1.1.0-arm64-darwin)")
      expect(updated_lockfile).to include("platform_native_gem (1.1.0-x86_64-darwin)")
      expect(updated_lockfile).to include("platform_native_gem (1.1.0-x86_64-linux-gnu)")
      expect(updated_lockfile).not_to include("platform_native_gem (1.1.0)\n")
      expect(updated_lockfile).not_to include("mini_portile2 (")
      expect(updated_lockfile).not_to include("linux-musl")
    end

    it "preserves the lockfile platform set" do
      expect(updated_lockfile).to include(
        "PLATFORMS\n" \
        "  aarch64-linux\n" \
        "  arm64-darwin\n" \
        "  x86_64-darwin\n" \
        "  x86_64-linux\n"
      )
      expect(updated_lockfile).not_to include("  ruby\n")
    end
  end

  context "when a platform does not have a platform-specific variant" do
    let(:project_name) { "platform_specific_gem_with_uncovered_platform" }

    it "keeps the required generic ruby variant and its unique dependencies" do
      expect(updated_lockfile).to include("platform_native_gem (1.1.0)\n")
      expect(updated_lockfile).to include("mini_portile2 (")
    end
  end
end
