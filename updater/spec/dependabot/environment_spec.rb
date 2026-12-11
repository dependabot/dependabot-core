# typed: false
# frozen_string_literal: true

require "spec_helper"

require "dependabot/environment"

RSpec.describe Dependabot::Environment do
  subject(:environment) { described_class }

  describe "::debug_enabled?" do
    after do
      # Reset the memoisation after each test
      environment.remove_instance_variable(:@debug_enabled)
    end

    it "is false by default" do
      allow(environment).to receive(:job_json).and_return({})
      allow(ENV).to receive(:fetch).with("DEPENDABOT_DEBUG", false).and_return(false)

      expect(environment).not_to be_debug_enabled
    end

    it "is true if enabled in ENV" do
      allow(environment).to receive(:job_json).and_return({})
      allow(ENV).to receive(:fetch).with("DEPENDABOT_DEBUG", false).and_return("true")

      expect(environment).to be_debug_enabled
    end

    it "is true if enabled in the job definition" do
      allow(environment).to receive(:job_json).and_return(
        {
          "job" => { "debug" => true }
        }
      )
      allow(ENV).to receive(:fetch).with("DEPENDABOT_DEBUG", false).and_return(false)

      expect(environment).to be_debug_enabled
    end
  end

  describe "::job_definition" do
    subject(:input) { environment.job_definition }

    let(:wire) { JSON.parse(fixture("jobs/job_with_credentials.json")) }

    before do
      allow(environment).to receive_messages(job_json: wire, job_id: "1", repo_contents_path: nil)
    end

    after do
      environment.remove_instance_variable(:@job_definition) if environment.instance_variable_defined?(:@job_definition)
    end

    it "parses the job once for fetch and update" do
      expect(input).to be(environment.job_definition)
      expect(input.fetch_definition.credentials).to be_empty
      expect(input.update_credentials.map { |credential| credential["host"] })
        .to contain_exactly("github.com", "my.rubygems-host.org")
      expect(input.fetch_credentials.first["username"]).to eq("x-access-token")
    end

    context "without root credentials" do
      before { wire.delete("credentials") }

      it "uses credential metadata for fetching" do
        expect(input.fetch_credentials.map { |credential| credential["host"] })
          .to contain_exactly("github.com", "my.rubygems-host.org")
      end
    end

    context "with null root credentials" do
      before { wire["credentials"] = nil }

      it "rejects them only when fetching credentials" do
        expect(input.update_credentials.length).to eq(2)
        expect { input.fetch_credentials }.to raise_error(TypeError, /credentials/)
      end
    end

    context "with malformed credential metadata and valid root credentials" do
      before { wire.fetch("job")["credentials-metadata"] = "invalid" }

      it "allows fetching and rejects the metadata for updating" do
        expect(input.fetch_credentials.first["username"]).to eq("x-access-token")
        expect { input.update_credentials }.to raise_error(TypeError, /credentials/)
      end
    end
  end
end
