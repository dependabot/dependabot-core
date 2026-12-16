# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "dependabot/python/file_fetcher"
require "dependabot/source"

RSpec.describe Dependabot::Python::FileFetcher do
  extend T::Sig

  sig { params(dir: String).returns(Dependabot::Python::FileFetcher) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  def local_fetcher(dir)
    source = Dependabot::Source.new(provider: "github", repo: "example/repo", directory: "/")
    fetcher = described_class.new(source: source, credentials: [], repo_contents_path: dir)
    allow(fetcher).to receive(:clone_repo_contents).and_return(dir)
    fetcher
  end

  it "identifies a malformed Poetry path before fetching it" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "pyproject.toml"), "[tool.poetry.dependencies]\nlib = {path = 123}")

      expect { local_fetcher(dir).files }
        .to raise_error(TypeError, "tool.poetry.dependencies.lib.path must be a string")
    end
  end

  it "discovers direct dev paths without expanding alternative requirements" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "pyproject.toml"), <<~TOML)
        [tool.poetry.dependencies]
        other = [{path = "ignored"}]
        [tool.poetry.dev-dependencies]
        lib = {path = "local"}
      TOML
      Dir.mkdir(File.join(dir, "local"))
      File.write(File.join(dir, "local/setup.py"), "")

      expect(local_fetcher(dir).files.select(&:support_file?).map(&:name)).to eq(["local/setup.py"])
    end
  end

  it "reports the requested Python version alongside nested requirements" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, ".python-version"), "3.12")
      Dir.mkdir(File.join(dir, "requirements"))
      File.write(File.join(dir, "requirements/dev.txt"), "attrs==24.1.0\n")
      fetcher = local_fetcher(dir)

      expect(fetcher.files.map(&:name)).to include("requirements/dev.txt")
      expect(fetcher.ecosystem_versions).to eq(languages: { python: { "raw" => "3.12", "max" => "3.12" } })
    end
  end
end
