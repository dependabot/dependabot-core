# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/npm_and_yarn/pnpm_lockfile_document"

RSpec.describe Dependabot::NpmAndYarn::PnpmLockfileDocument do
  let(:engine_document) do
    {
      "lockfileVersion" => "9.0",
      "importers" => { "." => { "dependencies" => { "etag" => { "specifier" => "^1.0.0", "version" => "1.8.0" } } } },
      "packages" => { "etag@1.8.0" => { "resolution" => { "integrity" => "sha512-etag==" } } },
      "snapshots" => { "etag@1.8.0" => {} }
    }
  end

  let(:v13_content) { "{\n\t\"lockfileVersion\": \"13.0\",\n\t\"projects\": {},\n}\n" }

  before do
    allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
      .with(
        command: Dependabot::NpmAndYarn::NativeHelpers.helper_path,
        function: "pnpm:readLockfileDocument",
        args: [kind_of(String)]
      )
      .and_return(engine_document)
  end

  describe ".read" do
    it "reads a v13 lockfile with pnpm's engine" do
      expect(described_class.read(v13_content)).to eq(engine_document)
    end

    it "parses the project document of a v9 lockfile as YAML without the helper" do
      content = <<~YAML
        ---
        lockfileVersion: '9.0'

        importers:

          .:
            configDependencies: {}
        ---
        lockfileVersion: '9.0'

        importers:

          .:
            dependencies:
              etag:
                specifier: ^1.0.0
                version: 1.8.0
      YAML

      expect(described_class.read(content)).to eq(
        "lockfileVersion" => "9.0",
        "importers" => { "." => { "dependencies" => { "etag" => { "specifier" => "^1.0.0", "version" => "1.8.0" } } } }
      )
      expect(Dependabot::SharedHelpers).not_to have_received(:run_helper_subprocess)
    end

    it "raises a parse error when pnpm cannot read the lockfile" do
      allow(Dependabot::SharedHelpers).to receive(:run_helper_subprocess)
        .and_raise(
          Dependabot::SharedHelpers::HelperSubprocessFailed.new(
            message: "The lockfileVersion of 6.0 is incompatible with this version of pnpm",
            error_context: {}
          )
        )

      expect { described_class.read(v13_content) }
        .to raise_error(Dependabot::DependencyFileNotParseable) do |error|
          expect(error.file_path).to eq("pnpm-lock.yaml")
          expect(error.message).to include("incompatible with this version of pnpm")
        end
    end
  end
end
