# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "base64"
require "dependabot/npm_and_yarn/file_fetcher"

RSpec.describe Dependabot::NpmAndYarn::FileFetcher do
  extend T::Sig

  sig { returns(T::Array[Dependabot::DependencyFile]) }
  subject(:files) { fetcher.files }

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(Dependabot::NpmAndYarn::FileFetcher) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  let(:fetcher) do
    described_class.new(
      source: Dependabot::Source.new(provider: "github", repo: "example/project", branch: "main", directory: "/"),
      credentials: []
    )
  end

  sig { returns(T::Hash[String, String]) }
  let(:support_files) { {} }

  sig { returns(String) }
  let(:directory_url) { "https://api.github.com/repos/example/project/contents/packages?ref=#{'a' * 40}" }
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
    stub_request(:get, %r{\Ahttps://api\.github\.com/repos/example/project/contents/?\?ref=a{40}\z})
      .to_return(
        status: 200,
        body: ["package.json", *support_files.keys].map do |name|
          { "name" => name, "path" => name, "type" => "file", "size" => 1 }
        end.to_json,
        headers: { "Content-Type" => "application/json" }
      )
    support_files.each do |name, content|
      stub_request(:get, "https://api.github.com/repos/example/project/contents/#{name}?ref=#{'a' * 40}")
        .to_return(
          status: 200,
          body: {
            "name" => name,
            "type" => "file",
            "content" => Base64.strict_encode64(content),
            "encoding" => "base64"
          }.to_json,
          headers: { "Content-Type" => "application/json" }
        )
    end
    stub_request(:get, "https://api.github.com/repos/example/project/contents/package.json?ref=#{'a' * 40}")
      .to_return(
        status: 200,
        body: {
          "name" => "package.json",
          "type" => "file",
          "content" => Base64.strict_encode64({ "workspaces" => [false] }.to_json),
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
  end

  context "with Lerna workspace discovery" do
    sig { returns(T::Hash[String, String]) }
    let(:support_files) { { "lerna.json" => { "packages" => ["packages/*"] }.to_json } }

    it "rejects malformed manifest workspaces before requesting directories" do
      stub_request(:get, directory_url)
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

      expect { files }.to raise_error(Dependabot::DependencyFileNotParseable, /workspaces/)
      expect(a_request(:get, directory_url)).not_to have_been_made
    end

    it "does not let a directory lookup failure mask the manifest error" do
      stub_request(:get, directory_url).to_raise(Octokit::TooManyRequests.new)

      expect { files }.to raise_error(Dependabot::DependencyFileNotParseable, /workspaces/)
      expect(a_request(:get, directory_url)).not_to have_been_made
    end
  end
end
