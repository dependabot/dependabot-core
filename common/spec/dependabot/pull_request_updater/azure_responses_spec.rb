# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/pull_request_updater/azure"

RSpec.describe Dependabot::PullRequestUpdater::Azure do
  extend T::Sig

  sig { returns(Dependabot::PullRequestUpdater::Azure) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  subject(:updater) do
    described_class.new(
      source: Dependabot::Source.new(provider: "azure", repo: "org/project/_git/repo"),
      base_commit: "basecommitsha",
      old_commit: "oldcommitsha",
      files: [Dependabot::DependencyFile.new(name: "Gemfile", content: "gem 'business'\n")],
      credentials: [],
      pull_request_number: 1
    )
  end

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(String) }
  let(:source_branch) { "dependabot/npm_and_yarn/business-1.5.0" }

  sig { returns(String) }
  let(:pull_request_body) { fixture("azure", "pull_request_details.json") }

  sig { returns(String) }
  let(:commits_body) { fixture("azure", "commits.json") }

  sig { returns(String) }
  let(:created_body) { fixture("azure", "create_new_branch.json") }

  sig { returns(String) }
  let(:primary_body) { fixture("azure", "update_ref.json") }

  sig { returns(String) }
  let(:deletion_body) { fixture("azure", "update_ref.json") }

  sig { returns(T::Array[Symbol]) }
  let(:mutations) { [] }
  # rubocop:enable RSpec/ScatteredLet

  before do
    allow(SecureRandom).to receive(:uuid).and_return("abcdef0-1234-1234-1234-123456789012")
    repo_url = "https://dev.azure.com/org/project/_apis/git/repositories/repo"
    stub_request(:get, "https://dev.azure.com/org/project/_apis/git/pullrequests/1")
      .to_return(status: 200, body: pull_request_body)
    stub_request(:get, "#{repo_url}/refs?filter=heads/#{source_branch}")
      .to_return(status: 200, body: fixture("azure", "pull_request_source_branch_details.json"))
    stub_request(:get, "#{repo_url}/commits?searchCriteria.itemVersion.version=#{source_branch}")
      .to_return(status: 200, body: commits_body)
    stub_request(:post, "#{repo_url}/pushes?api-version=5.0").to_return do
      mutations << :create
      { status: 201, body: created_body }
    end
    stub_request(:post, "#{repo_url}/refs?api-version=5.0").to_return do |request|
      deletion = JSON.parse(request.body).first.fetch("newObjectId") == ("0" * 40)
      mutations << (deletion ? :delete : :update)
      { status: 200, body: deletion ? deletion_body : primary_body }
    end
  end

  context "with a malformed source commit ID" do
    sig { returns(String) }
    let(:commits_body) { JSON.dump("value" => [{ "commitId" => 42, "comment" => "Current message" }]) }

    it "reports the commit before creating a temporary branch" do
      expect { updater.update }
        .to raise_error(Dependabot::PullRequestUpdater::Azure::PullRequestUpdateFailed, /commitId.*must be a string/)
      expect(mutations).to be_empty
    end
  end

  context "with a non-object created-commit response" do
    sig { returns(String) }
    let(:created_body) { "42" }

    it "reports the created-commit operation without trying to move the source ref" do
      expect { updater.update }
        .to raise_error(Dependabot::PullRequestUpdater::Azure::PullRequestUpdateFailed, /created commit.*object/)
      expect(mutations).to eq([:create])
    end
  end

  context "with invalid created-commit JSON" do
    sig { returns(String) }
    let(:created_body) { "not-json" }

    it "reports a contextual operation error" do
      expect { updater.update }
        .to raise_error(Dependabot::PullRequestUpdater::Azure::PullRequestUpdateFailed, /created commit.*JSON/)
      expect(mutations).to eq([:create])
    end
  end

  context "with unused malformed response fields" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(String) }
    let(:pull_request_body) do
      JSON.dump("sourceRefName" => "refs/heads/#{source_branch}", "unused" => [42, false])
    end

    sig { returns(String) }
    let(:created_body) do
      JSON.dump("refUpdates" => [{ "newObjectId" => "newcommitsha" }, { "newObjectId" => false }])
    end

    sig { returns(String) }
    let(:primary_body) { JSON.dump("value" => [{ "success" => true, "customMessage" => 42 }]) }

    sig { returns(String) }
    let(:deletion_body) { JSON.dump("value" => [{ "success" => 42, "customMessage" => false }]) }
    # rubocop:enable RSpec/ScatteredLet

    it "updates and cleans up without consuming unused fields" do
      expect(updater.update).to be_nil
      expect(mutations).to eq(%i(create update delete))
    end
  end

  context "with no source commits" do
    sig { returns(String) }
    let(:commits_body) { JSON.dump("value" => []) }

    it "reports the missing commit before any mutation" do
      expect { updater.update }
        .to raise_error(Dependabot::PullRequestUpdater::Azure::PullRequestUpdateFailed, /source branch commits/)
      expect(mutations).to be_empty
    end
  end

  context "with a malformed source commit message" do
    sig { returns(String) }
    let(:commits_body) { JSON.dump("value" => [{ "commitId" => "sourcecommitsha", "comment" => false }]) }

    it "reports the message before any mutation" do
      expect { updater.update }
        .to raise_error(Dependabot::PullRequestUpdater::Azure::PullRequestUpdateFailed, /commit comment/)
      expect(mutations).to be_empty
    end
  end

  context "with a malformed PR source ref" do
    sig { returns(String) }
    let(:pull_request_body) { JSON.dump("sourceRefName" => 42) }

    it "reports the source ref before any mutation" do
      expect { updater.update }
        .to raise_error(Dependabot::PullRequestUpdater::Azure::PullRequestUpdateFailed, /pull request sourceRefName/)
      expect(mutations).to be_empty
    end
  end

  context "with a non-array created refUpdates value" do
    sig { returns(String) }
    let(:created_body) { JSON.dump("refUpdates" => 42) }

    it "reports the consumed collection" do
      expect { updater.update }
        .to raise_error(Dependabot::PullRequestUpdater::Azure::PullRequestUpdateFailed, /created commit refUpdates/)
      expect(mutations).to eq([:create])
    end
  end

  context "with a non-object created refUpdates entry" do
    sig { returns(String) }
    let(:created_body) { JSON.dump("refUpdates" => [1]) }

    it "reports the consumed entry" do
      expect { updater.update }
        .to raise_error(Dependabot::PullRequestUpdater::Azure::PullRequestUpdateFailed, /created commit entry/)
      expect(mutations).to eq([:create])
    end
  end

  context "with a malformed created commit ID" do
    sig { returns(String) }
    let(:created_body) { JSON.dump("refUpdates" => [{ "newObjectId" => false }]) }

    it "reports the ID without updating the source branch" do
      expect { updater.update }
        .to raise_error(Dependabot::PullRequestUpdater::Azure::PullRequestUpdateFailed, /created commit newObjectId/)
      expect(mutations).to eq([:create])
    end
  end

  context "with an invalid later refUpdates entry" do
    sig { returns(String) }
    let(:created_body) { JSON.dump("refUpdates" => [{ "newObjectId" => "newcommitsha" }, 42]) }

    it "retains the existing whole-array object-shape check" do
      expect { updater.update }
        .to raise_error(Dependabot::PullRequestUpdater::Azure::PullRequestUpdateFailed, /created commit entry/)
      expect(mutations).to eq([:create])
    end
  end

  context "with an unsuccessful primary ref update" do
    sig { returns(String) }
    let(:primary_body) { JSON.dump("value" => [{ "success" => false, "customMessage" => "Update rejected" }]) }

    it "cleans up before reporting the failure message" do
      expect { updater.update }
        .to raise_error(Dependabot::PullRequestUpdater::Azure::PullRequestUpdateFailed, "Update rejected")
      expect(mutations).to eq(%i(create update delete))
    end
  end

  context "with a missing primary success value" do
    sig { returns(String) }
    let(:primary_body) { JSON.dump("value" => [{}]) }

    it "retains unsuccessful-result behavior after cleanup" do
      expect { updater.update }.to raise_error(Dependabot::PullRequestUpdater::Azure::PullRequestUpdateFailed)
      expect(mutations).to eq(%i(create update delete))
    end
  end

  context "with a malformed primary success value" do
    sig { returns(String) }
    let(:primary_body) { JSON.dump("value" => [{ "success" => 42 }]) }

    it "cleans up before decoding the primary result" do
      expect { updater.update }
        .to raise_error(Dependabot::PullRequestUpdater::Azure::PullRequestUpdateFailed, /updated ref success/)
      expect(mutations).to eq(%i(create update delete))
    end
  end

  context "with a malformed failure message" do
    sig { returns(String) }
    let(:primary_body) { JSON.dump("value" => [{ "success" => false, "customMessage" => 42 }]) }

    it "cleans up before decoding the failure message" do
      expect { updater.update }
        .to raise_error(Dependabot::PullRequestUpdater::Azure::PullRequestUpdateFailed, /updated ref customMessage/)
      expect(mutations).to eq(%i(create update delete))
    end
  end
end
