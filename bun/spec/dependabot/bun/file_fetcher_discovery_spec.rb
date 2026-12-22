# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "base64"
require "tmpdir"
require "dependabot/bun/file_fetcher"

RSpec.describe Dependabot::Bun::FileFetcher do
  extend T::Sig

  sig { returns(T::Array[Dependabot::DependencyFile]) }
  subject(:files) { fetcher.files }

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(Dependabot::Bun::FileFetcher) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  let(:fetcher) do
    described_class.new(
      source: Dependabot::Source.new(provider: "github", repo: "example/project", branch: "main", directory: "/"),
      credentials: []
    )
  end

  sig { returns(String) }
  let(:listing_url) { "https://api.github.com/repos/example/project/contents/?ref=#{'a' * 40}" }

  sig { returns(String) }
  let(:manifest_content) { '{"workspaces":[false]}' }
  # rubocop:enable RSpec/ScatteredLet

  before do
    stub_request(:get, %r{\Ahttps://api\.github\.com/repos/example/project/})
      .to_return(status: 404)
    stub_request(:get, "https://api.github.com/repos/example/project/git/refs/heads/main")
      .to_return(
        status: 200,
        body: { "object" => { "sha" => "a" * 40 } }.to_json,
        headers: { "Content-Type" => "application/json" }
      )
    stub_request(:get, listing_url)
      .to_return(
        status: 200,
        body: [{ "name" => "package.json", "path" => "package.json", "type" => "file", "size" => 1 }].to_json,
        headers: { "Content-Type" => "application/json" }
      )
    stub_request(:get, "https://api.github.com/repos/example/project/contents/package.json?ref=#{'a' * 40}")
      .to_return(
        status: 200,
        body: {
          "name" => "package.json",
          "type" => "file",
          "content" => Base64.strict_encode64(manifest_content),
          "encoding" => "base64"
        }.to_json,
        headers: { "Content-Type" => "application/json" }
      )
  end

  it "classifies malformed consumed workspace patterns as an input-file error" do
    expect { files }
      .to raise_error(Dependabot::DependencyFileNotParseable, /workspaces/) do |error|
      expect(error.file_path).to eq("/package.json")
    end

    expect(a_request(:get, listing_url)).not_to have_been_made
  end

  context "with an absolute dependency path" do
    sig { override.returns(String) }
    let(:manifest_content) { '{"dependencies":{"demo":"/outside"}}' }

    it "rejects the absolute path" do
      expect { files }.to raise_error(Dependabot::PathDependenciesNotReachable) do |error|
        expect(error.dependencies).to eq(["demo at /outside"])
      end
    end
  end

  context "with a dependency that traverses above the repository" do
    sig { override.returns(String) }
    let(:manifest_content) { '{"dependencies":{"demo":"file:../../outside"}}' }

    it "rejects excessive parent traversal after stripping the file prefix" do
      expect { files }.to raise_error(Dependabot::PathDependenciesNotReachable) do |error|
        expect(error.dependencies).to eq(["demo at ../../outside"])
      end
    end
  end

  it "resolves local links relative to their workspace and skips excluded workspaces" do
    Dir.mktmpdir do |directory|
      local = described_class.new(source: fetcher.source, credentials: [], repo_contents_path: directory)
      allow(local).to receive(:clone_repo_contents).and_return(directory)
      local.exclude_paths = ["ignored"]
      File.write(File.join(directory, "package.json"), '{"workspaces":["app","ignored"]}')
      %w(app ignored shared).each { |name| Dir.mkdir(File.join(directory, name)) }
      File.write(File.join(directory, "app/package.json"), '{"resolutions":{"**/@org/demo":"link:../shared"}}')
      File.write(File.join(directory, "ignored/package.json"), '{"dependencies":{"bad":"/outside"}}')
      File.write(File.join(directory, "shared/package.json"), "{}")

      expect(local.files.map { |file| [file.name, file.support_file?] })
        .to eq([["package.json", false], ["app/package.json", false], ["shared/package.json", true]])
    end
  end

  context "when the support-file directory listing is rate limited" do
    before do
      stub_request(:get, listing_url).to_raise(Octokit::TooManyRequests.new)
    end

    it "does not let the lookup failure mask the workspace parse error" do
      expect { files }.to raise_error(Dependabot::DependencyFileNotParseable, /workspaces/)
      expect(a_request(:get, listing_url)).not_to have_been_made
    end
  end
end
