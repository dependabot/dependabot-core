# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/python/file_updater/pipfile_preparer"

RSpec.describe Dependabot::Python::FileUpdater::PipfilePreparer do
  extend T::Sig

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(Dependabot::Python::FileUpdater::PipfilePreparer) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  let(:preparer) do
    described_class.new(pipfile: Dependabot::DependencyFile.new(name: "Pipfile", content: pipfile_content))
  end

  sig { returns(String) }
  let(:pipfile_content) do
    fixture("pipfile_files", pipfile_fixture_name)
  end

  sig { returns(String) }
  let(:pipfile_fixture_name) { "version_not_specified" }
  # rubocop:enable RSpec/ScatteredLet

  describe "#replace_sources" do
    sig { returns(String) }
    subject(:updated_content) { preparer.replace_sources(credentials) }

    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(T::Array[Dependabot::Credential]) }
    let(:credentials) do
      [Dependabot::Credential.new(
        {
          "type" => "git_source",
          "host" => "github.com",
          "username" => "x-access-token",
          "password" => "token"
        }
      ), Dependabot::Credential.new(
        {
          "type" => "python_index",
          "index-url" => "https://username:password@pypi.posrip.com/pypi/"
        }
      )]
    end

    sig { returns(String) }
    let(:pipfile_fixture_name) { "version_not_specified" }
    # rubocop:enable RSpec/ScatteredLet

    it "adds the source" do
      expect(updated_content).to include(
        "[[source]]\n" \
        "name = \"dependabot-inserted-index-0\"\n" \
        "url = \"https://username:password@pypi.posrip.com/pypi/\"\n"
      )
    end

    context "with auth details provided as a token" do
      sig { returns(T::Array[Dependabot::Credential]) }
      let(:credentials) do
        [Dependabot::Credential.new(
          {
            "type" => "git_source",
            "host" => "github.com",
            "username" => "x-access-token",
            "password" => "token"
          }
        ), Dependabot::Credential.new(
          {
            "type" => "python_index",
            "index-url" => "https://pypi.posrip.com/pypi/",
            "token" => "username:password"
          }
        )]
      end

      it "adds the source" do
        expect(updated_content).to include(
          "[[source]]\n" \
          "name = \"dependabot-inserted-index-0\"\n" \
          "url = \"https://username:password@pypi.posrip.com/pypi/\"\n"
        )
      end
    end

    context "with auth details provided in Pipfile" do
      # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
      sig { returns(T::Array[Dependabot::Credential]) }
      let(:credentials) do
        [Dependabot::Credential.new(
          {
            "type" => "git_source",
            "host" => "github.com",
            "username" => "x-access-token",
            "password" => "token"
          }
        ), Dependabot::Credential.new(
          {
            "type" => "python_index",
            "index-url" => "https://pypi.posrip.com/pypi/",
            "token" => "username:password"
          }
        )]
      end

      sig { returns(String) }
      let(:pipfile_fixture_name) { "private_source_auth" }
      # rubocop:enable RSpec/ScatteredLet

      it "keeps source config" do
        expect(updated_content).to include(
          "[[source]]\n" \
          "name = \"internal-pypi\"\n" \
          "url = \"https://username:password@pypi.posrip.com/pypi/\"\n" \
          "verify_ssl = true\n"
        )
      end
    end
  end
end
