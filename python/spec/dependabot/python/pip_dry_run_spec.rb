# typed: false
# frozen_string_literal: true

require "json"
require "spec_helper"
require "dependabot/python/pip_dry_run"

RSpec.describe Dependabot::Python::PipDryRun do
  subject(:pip_dry_run) { described_class.new(dependency_files: [], credentials: []) }

  describe "#run" do
    subject(:run) do
      Dependabot::SharedHelpers.in_a_temporary_directory { pip_dry_run.run("requirements.txt") }
    end

    let(:report) { { "version" => "1", "install" => [{ "metadata" => { "name" => "a", "version" => "1.0" } }] } }

    before do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do
        File.write(described_class::REPORT_FILENAME, JSON.dump(report))
        ""
      end
    end

    it "bounds pip with a wall-clock timeout" do
      run

      expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
        .with(start_with("timeout -k 5 300 pyenv exec pip install --dry-run"), any_args)
    end

    it "returns the report's install entries" do
      expect(run).to eq(report.fetch("install"))
    end

    context "when the report has an unsupported version" do
      let(:report) { { "version" => "2", "install" => [] } }

      it "raises an invalid report error" do
        expect { run }.to raise_error(described_class::InvalidPipReport, /unsupported pip report version: "2"/)
      end
    end

    context "when the report has no version" do
      let(:report) { { "install" => [] } }

      it "raises an invalid report error" do
        expect { run }.to raise_error(described_class::InvalidPipReport, /unsupported pip report version: nil/)
      end
    end

    context "when pip runs past the timeout" do
      before do
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_raise(
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(
            message: "Collecting a",
            error_context: { process_exit_value: "pid 42 exit 124" }
          )
        )
      end

      it "raises a timeout error" do
        expect { run }.to raise_error(described_class::TimedOut, /timed out after 300 seconds/)
      end
    end

    context "when pip fails for another reason" do
      before do
        allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_raise(
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(
            message: "ResolutionImpossible",
            error_context: { process_exit_value: "pid 42 exit 1" }
          )
        )
      end

      it "re-raises the pip failure" do
        expect { run }.to raise_error(Dependabot::SharedHelpers::HelperSubprocessFailed, "ResolutionImpossible") do |e|
          expect(e).not_to be_a(described_class::TimedOut)
        end
      end
    end
  end
end
