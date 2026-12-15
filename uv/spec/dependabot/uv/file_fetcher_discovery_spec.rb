# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "dependabot/source"
require "dependabot/uv/file_fetcher"

RSpec.describe Dependabot::Uv::FileFetcher do
  extend T::Sig

  sig { params(dir: String).returns(Dependabot::Uv::FileFetcher) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  def local_fetcher(dir)
    source = Dependabot::Source.new(provider: "github", repo: "example/repo", directory: "/")
    fetcher = described_class.new(source: source, credentials: [], repo_contents_path: dir)
    allow(fetcher).to receive(:clone_repo_contents).and_return(dir)
    fetcher
  end

  it "identifies the uv source with a malformed path" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "pyproject.toml"), "[tool.uv.sources]\nMy_Lib = {path = 123}")

      expect { local_fetcher(dir).files }.to raise_error(TypeError, "tool.uv.sources.My_Lib.path must be a string")
    end
  end

  it "fetches only direct path sources as support files" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "pyproject.toml"), <<~TOML)
        [tool.uv.sources]
        local = {path = "lib"}
        ignored = [{path = "other"}]
        remote = {git = "https://example.com/project"}
      TOML
      Dir.mkdir(File.join(dir, "lib"))
      File.write(File.join(dir, "lib/pyproject.toml"), "[project]\nname = 'local'")

      expect(local_fetcher(dir).files.select(&:support_file?).map(&:name)).to eq(["lib/pyproject.toml"])
    end
  end
end
