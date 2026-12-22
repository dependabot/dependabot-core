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
  let(:manifest_content) { { "workspaces" => [false] }.to_json }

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
  end

  context "with a valid manifest" do
    sig { override.returns(String) }
    let(:manifest_content) { "{}" }

    context "with a malformed Lerna pattern" do
      sig { override.returns(T::Hash[String, String]) }
      let(:support_files) { { "lerna.json" => '{"packages":["packages/*",42]}' } }

      it "reports the index before expanding earlier globs" do
        expect { files }.to raise_error(Dependabot::DependencyFileNotParseable, /packages\[1\]/) do |error|
          expect(error.file_path).to eq("/lerna.json")
        end
        expect(a_request(:get, directory_url)).not_to have_been_made
      end
    end

    context "with a malformed pnpm pattern" do
      sig { override.returns(T::Hash[String, String]) }
      let(:support_files) do
        { "pnpm-lock.yaml" => "lockfileVersion: '9.0'", "pnpm-workspace.yaml" => "packages: [false]" }
      end

      it "identifies the workspace file" do
        expect { files }.to raise_error(Dependabot::DependencyFileNotParseable, /packages\[0\]/) do |error|
          expect(error.file_path).to eq("/pnpm-workspace.yaml")
        end
      end
    end

    context "with a non-string shrinkwrap version" do
      sig { override.returns(T::Hash[String, String]) }
      let(:support_files) do
        { "npm-shrinkwrap.json" => '{"lockfileVersion":1,"dependencies":{"demo":{"version":42}}}' }
      end

      it "reports the dependency and lockfile" do
        expect { files }
          .to raise_error(Dependabot::DependencyFileNotParseable, /dependencies\.demo\.version/) do |error|
          expect(error.file_path).to eq("/npm-shrinkwrap.json")
        end
      end
    end

    context "with a null lockfile version" do
      sig { override.returns(T::Hash[String, String]) }
      let(:support_files) do
        { "package-lock.json" => '{"lockfileVersion":1,"dependencies":{"missing":{},"demo":{"version":null}}}' }
      end

      it "distinguishes a missing version from an explicitly invalid one" do
        expect { files }.to raise_error(Dependabot::DependencyFileNotParseable, /dependencies\.demo\.version/)
      end
    end

    context "with an invalid dependency map" do
      sig { override.returns(T::Hash[String, String]) }
      let(:support_files) { { "npm-shrinkwrap.json" => '{"lockfileVersion":1,"dependencies":false}' } }

      it "does not silently drop the lockfile dependencies" do
        expect { files }.to raise_error(Dependabot::DependencyFileNotParseable, /dependencies/)
      end
    end

    context "with a recursive workspace alias" do
      sig { override.returns(T::Hash[String, String]) }
      let(:support_files) do
        { "pnpm-lock.yaml" => "lockfileVersion: '9.0'", "pnpm-workspace.yaml" => "packages:\n  packages: &p [*p]" }
      end

      it "reports the recursive array as a workspace error" do
        expect { files }.to raise_error(Dependabot::DependencyFileNotParseable, /recursive array/)
      end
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
