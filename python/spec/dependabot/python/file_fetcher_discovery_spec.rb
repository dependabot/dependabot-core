# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "dependabot/python/file_fetcher"
require "dependabot/source"

RSpec.describe Dependabot::Python::FileFetcher do
  extend T::Sig

  sig do
    params(dir: String, directory: String, options: T::Hash[Symbol, Object])
      .returns(Dependabot::Python::FileFetcher)
  end
  def local_fetcher(dir, directory: "/", options: {})
    source = Dependabot::Source.new(provider: "github", repo: "example/repo", directory: directory)
    fetcher = described_class.new(source: source, credentials: [], repo_contents_path: dir, options: options)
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

  it "discovers only the requirements files owned by each graph job directory" do
    Dir.mktmpdir do |dir|
      Dir.mkdir(File.join(dir, "requirements"))
      File.write(File.join(dir, "requirements.txt"), <<~TXT)
        -r requirements/dev.txt
        --constraint=requirements/dev.in
        -c constraints.txt
        attrs==24.1.0
      TXT
      File.write(File.join(dir, "constraints.txt"), "attrs==24.1.0\n")
      File.write(File.join(dir, "requirements/dev.txt"), "requests==2.32.5\n")
      File.write(File.join(dir, "requirements/dev.in"), "requests\n")
      options = { graph_job: true }

      root_files = local_fetcher(dir, options: options).files
      expect(root_files.map(&:path)).to contain_exactly("/requirements.txt", "/constraints.txt")
      expect(root_files.find { |file| file.name == "requirements.txt" }&.content)
        .to eq("-c constraints.txt\nattrs==24.1.0\n")
      expect(local_fetcher(dir, directory: "/requirements", options: options).files.map(&:path))
        .to contain_exactly("/requirements/dev.txt", "/requirements/dev.in")

      File.delete(File.join(dir, "requirements.txt"))
      File.delete(File.join(dir, "constraints.txt"))
      expect { local_fetcher(dir, options: options).files }.to raise_error(Dependabot::DependencyFileNotFound)
    end
  end
end
