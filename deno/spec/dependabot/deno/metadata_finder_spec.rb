# typed: false
# frozen_string_literal: true

# Sorbet cannot resolve the dependency fixture defined only in child contexts.

require "spec_helper"
require "dependabot/deno/metadata_finder"
require "dependabot/dependency"

RSpec.describe Dependabot::Deno::MetadataFinder do
  let(:finder) do
    described_class.new(
      dependency: dependency,
      credentials: credentials
    )
  end
  let(:credentials) do
    [Dependabot::Credential.new(
      {
        "type" => "git_source",
        "host" => "github.com",
        "username" => "x-access-token",
        "password" => "token"
      }
    )]
  end

  context "with a jsr dependency" do
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "@std/path",
        version: "1.0.0",
        requirements: [{
          requirement: "^1.0.0",
          file: "deno.json",
          groups: ["imports"],
          source: { type: "jsr" }
        }],
        package_manager: "deno"
      )
    end

    it "returns nil source for jsr packages" do
      expect(finder.source_url).to be_nil
    end
  end

  context "with an npm dependency" do
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "chalk",
        version: "5.3.0",
        requirements: [{
          requirement: "^5.3.0",
          file: "deno.json",
          groups: ["imports"],
          source: { "type" => "npm" }
        }],
        package_manager: "deno"
      )
    end

    before do
      stub_request(:get, "https://registry.npmjs.org/chalk")
        .to_return(
          status: 200,
          body: {
            "repository" => { "type" => "git", "url" => "https://github.com/chalk/chalk" },
            "versions" => {}
          }.to_json
        )
    end

    it "finds the source URL from npm" do
      expect(finder.source_url).to eq("https://github.com/chalk/chalk")
    end

    context "when the repository npm names is private" do
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "chalk",
          version: "5.3.0",
          previous_version: "4.0.0",
          requirements: [{
            requirement: "^5.3.0",
            file: "deno.json",
            groups: ["imports"],
            source: { "type" => "npm" }
          }],
          previous_requirements: [{
            requirement: "^4.0.0",
            file: "deno.json",
            groups: ["imports"],
            source: { "type" => "npm" }
          }],
          package_manager: "deno"
        )
      end

      before do
        stub_request(:get, "https://api.github.com/repos/chalk/chalk").to_return(
          status: 200,
          body: { private: true }.to_json,
          headers: { "Content-Type" => "application/json" }
        )
      end

      it "doesn't read content from the repository" do
        expect(finder.upgrade_guide_text).to be_nil
        expect(finder.changelog_text).to be_nil
        expect(WebMock).not_to have_requested(:get, %r{\Ahttps://api\.github\.com/repos/chalk/chalk/})
      end
    end

    context "when the registry returns malformed JSON" do
      before do
        stub_request(:get, "https://registry.npmjs.org/chalk")
          .to_return(status: 200, body: "<html>oops</html>")
      end

      it "returns nil" do
        expect(finder.source_url).to be_nil
      end
    end

    context "when the registry times out" do
      before do
        stub_request(:get, "https://registry.npmjs.org/chalk").to_timeout
      end

      it "returns nil" do
        expect(finder.source_url).to be_nil
      end
    end
  end
end
