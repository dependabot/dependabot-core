# typed: false
# frozen_string_literal: true

require "spec_helper"
require "open3"
require "fileutils"
require "tmpdir"

RSpec.describe "helpers/corepack-runtime.js" do # rubocop:disable RSpec/DescribeClass
  let(:script) { File.expand_path("../../../helpers/corepack-runtime.js", __dir__) }

  let(:tools_directory) { Dir.mktmpdir }

  after { FileUtils.remove_entry(tools_directory) }

  it "runs the image's npm without handing it off to the project Node" do
    node, = Open3.capture2("which", "node")
    skip "node is not installed" if node.strip.empty?

    npm = File.join(tools_directory, "npm")
    File.symlink(script, npm)

    stdout, stderr, status = Open3.capture3(
      { "DEPENDABOT_PROJECT_NODE" => "/nonexistent/node" }, node.strip, npm, "--version"
    )

    expect(status).to be_success, stderr
    expect(stdout.strip).to match(/\A\d+\.\d+\.\d+/)
  end
end
