# typed: false
# frozen_string_literal: true

require "spec_helper"
require "dependabot/npm_and_yarn/helpers"

RSpec.describe Dependabot::NpmAndYarn::Helpers do
  describe "npm wrapper" do
    let(:wrapper_path) { File.expand_path("../../../helpers/npm-runtime", __dir__) }
    let(:dockerfile) { File.read(File.expand_path("../../../Dockerfile", __dir__)) }

    it "runs npm with the image's Node rather than the project Node on PATH" do
      expect(File.executable?(wrapper_path)).to be(true)
      expect(File.read(wrapper_path)).to include(
        'exec /usr/bin/node /usr/lib/node_modules/npm/bin/npm-cli.js "$@"'
      )
    end

    it "installs the wrapper instead of symlinking the npm script, whose shebang resolves to the project Node" do
      expect(dockerfile).to include("npm_and_yarn/helpers/npm-runtime /opt/node-tools/npm")
      expect(dockerfile).not_to include('ln -s "$(command -v npm)" /opt/node-tools/npm')
    end
  end
end
