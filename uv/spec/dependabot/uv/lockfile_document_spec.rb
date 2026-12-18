# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/uv/lockfile_document"

RSpec.describe Dependabot::Uv::LockfileDocument do
  subject(:document) { described_class.from_file(file) }

  let(:file) { Dependabot::DependencyFile.new(name: "uv.lock", content: content) }
  let(:content) do
    <<~TOML
      [manifest]
      members = ["Root_Project", false, "second"]

      [[package]]
      name = "Root_Project"
      source = { editable = false }
      dependencies = ["Foo_Bar", { name = "other" }, false, { name = 1 }]
      optional-dependencies = { extra = ["Foo_Bar", { name = "optional" }], ignored = false }
      dev-dependencies = { test = ["test"] }

      [[package]]
      name = "Foo_Bar"
      version = "1.0"
      dependencies = false

      [[package]]
      name = "Foo_Bar"
      version = "2.0"
      optional-dependencies = false

      [[package]]
      name = 12
      version = false
    TOML
  end

  it "retains only string workspace members without normalizing them" do
    expect(document.workspace_members).to eq(%w(Root_Project second))
  end

  it "retains package occurrences and versionless graph roots" do
    packages = document.graph_packages

    expect(packages.map(&:name)).to eq(["Root_Project", "Foo_Bar", "Foo_Bar", nil])
    expect(packages.map(&:version)).to eq([nil, "1.0", "2.0", nil])
    expect(packages.map(&:local_source)).to eq([true, false, false, false])
  end

  it "decodes each edge group without normalizing or deduplicating names" do
    root = document.graph_packages.first

    expect(root.dependencies.map(&:name)).to eq(%w(Foo_Bar other))
    expect(root.optional_dependency_groups.values.flatten.map(&:name)).to eq(%w(Foo_Bar optional))
    expect(root.dev_dependencies.map(&:name)).to eq(["test"])
    expect(document.graph_packages.drop(1).map(&:dependencies)).to eq([[], [], []])
  end

  describe "#development_dependency_names" do
    context "when development groups are stored in the manifest" do
      let(:content) do
        <<~TOML
          [manifest.dependency-groups]
          dev = [{ name = "pre-commit" }]

          [[package]]
          name = "pre-commit"
          version = "4.2.0"
          dependencies = [{ name = "cfgv" }]

          [[package]]
          name = "cfgv"
          version = "3.4.0"
        TOML
      end

      it "includes the group dependencies and their transitive dependencies" do
        expect(document.development_dependency_names).to eq(Set["pre-commit", "cfgv"])
      end
    end

    context "when manifest groups request package extras" do
      let(:content) do
        <<~TOML
          [manifest.dependency-groups]
          dev = [{ name = "requests", extras = ["socks"] }]

          [[package]]
          name = "requests"
          version = "2.32.3"
          [package.optional-dependencies]
          socks = [{ name = "pysocks" }]

          [[package]]
          name = "pysocks"
          version = "1.7.1"
        TOML
      end

      it "includes the requested extras' dependencies" do
        expect(document.development_dependency_names).to eq(Set["requests", "pysocks"])
      end
    end

    context "when different forks resolve different versions of a dependency" do
      let(:content) do
        <<~TOML
          [[package]]
          name = "project"
          version = "0.1.0"
          source = { virtual = "." }
          dependencies = [{ name = "foo", version = "1.0" }]
          dev-dependencies = { dev = [{ name = "foo", version = "2.0" }] }

          [[package]]
          name = "foo"
          version = "1.0"
          dependencies = [{ name = "production-leaf" }]

          [[package]]
          name = "foo"
          version = "2.0"
          dependencies = [{ name = "development-leaf" }]

          [[package]]
          name = "production-leaf"
          version = "1.0"

          [[package]]
          name = "development-leaf"
          version = "1.0"
        TOML
      end

      it "traverses only the package version selected by each dependency edge" do
        expect(document.development_dependency_names).to include("development-leaf")
        expect(document.development_dependency_names).not_to include("production-leaf")
      end
    end

    context "when different forks resolve the same version from different sources" do
      let(:content) do
        <<~TOML
          [[package]]
          name = "project"
          version = "0.1.0"
          source = { virtual = "." }
          dependencies = [{ name = "foo", source = { git = "https://example.com/prod.git" } }]
          dev-dependencies = { dev = [
            { name = "foo", source = { git = "https://example.com/dev.git" } },
          ] }

          [[package]]
          name = "foo"
          version = "1.0"
          source = { git = "https://example.com/prod.git" }
          dependencies = [{ name = "production-leaf" }]

          [[package]]
          name = "foo"
          version = "1.0"
          source = { git = "https://example.com/dev.git" }
          dependencies = [{ name = "development-leaf" }]

          [[package]]
          name = "production-leaf"
          version = "1.0"

          [[package]]
          name = "development-leaf"
          version = "1.0"
        TOML
      end

      it "traverses only the package source selected by each dependency edge" do
        expect(document.development_dependency_names).to include("development-leaf")
        expect(document.development_dependency_names).not_to include("production-leaf")
      end
    end

    context "when local dependencies are not workspace roots" do
      let(:content) do
        <<~TOML
          [[package]]
          name = "project"
          version = "0.1.0"
          source = { virtual = "." }
          dev-dependencies = { dev = [{ name = "local-dev" }] }

          [[package]]
          name = "local-dev"
          version = "0.1.0"
          source = { editable = "packages/local-dev" }
          dependencies = [{ name = "runtime-only" }]

          [[package]]
          name = "runtime-only"
          version = "1.0.0"
        TOML
      end

      it "does not treat a path dependency as another project root" do
        expect(document.development_dependency_names).to include("runtime-only")
      end
    end

    context "when dependencies request package extras" do
      let(:content) do
        <<~TOML
          [[package]]
          name = "project"
          version = "0.1.0"
          source = { virtual = "." }
          dependencies = [{ name = "requests" }]
          dev-dependencies = { dev = [{ name = "requests", extra = ["socks"] }] }

          [[package]]
          name = "requests"
          version = "2.32.3"
          [package.optional-dependencies]
          socks = [{ name = "pysocks" }]

          [[package]]
          name = "pysocks"
          version = "1.7.1"
        TOML
      end

      it "follows only the optional dependencies for requested extras" do
        expect(document.development_dependency_names).to include("pysocks")
      end
    end

    context "when a development dependency requests an extra after a plain reference" do
      let(:content) do
        <<~TOML
          [[package]]
          name = "project"
          version = "0.1.0"
          source = { virtual = "." }
          dev-dependencies = { dev = [
            { name = "requests", extra = ["socks"] },
            { name = "requests" },
          ] }

          [[package]]
          name = "requests"
          version = "2.32.3"
          [package.optional-dependencies]
          socks = [{ name = "pysocks" }]

          [[package]]
          name = "pysocks"
          version = "1.7.1"
        TOML
      end

      it "re-expands the package when a new extra is discovered" do
        expect(document.development_dependency_names).to include("pysocks")
      end
    end

    context "when dependency names need PEP 503 normalization" do
      let(:content) do
        <<~TOML
          [[package]]
          name = "project"
          version = "0.1.0"
          source = { virtual = "." }
          dev-dependencies = { dev = ["Foo_Bar"] }

          [[package]]
          name = "foo-bar"
          version = "1.0.0"
          dependencies = [{ name = "Baz_Bar" }]

          [[package]]
          name = "baz-bar"
          version = "2.0.0"
        TOML
      end

      it "normalizes transitive dependency names before lookup" do
        expect(document.development_dependency_names).to eq(Set["foo-bar", "baz-bar"])
      end
    end

    context "when a package is reachable from production and development roots" do
      let(:content) do
        <<~TOML
          [[package]]
          name = "project"
          version = "0.1.0"
          source = { virtual = "." }
          dependencies = [{ name = "shared" }]
          dev-dependencies = { dev = [{ name = "dev-tool" }] }

          [[package]]
          name = "shared"
          version = "1.0.0"

          [[package]]
          name = "dev-tool"
          version = "1.0.0"
          dependencies = [{ name = "shared" }]
        TOML
      end

      it "keeps the dependency classified as production" do
        expect(document.development_dependency_names).not_to include("shared")
      end
    end
  end

  context "with non-object packages and an invalid manifest" do
    let(:content) do
      <<~TOML
        manifest = false
        package = [false, "ignored", { name = "valid", version = "1" }]
      TOML
    end

    it "skips non-object graph entries" do
      expect(document.graph_packages.map(&:name)).to eq(["valid"])
      expect(document.workspace_members).to eq([])
    end
  end

  context "with no packages" do
    let(:content) { "" }

    it "returns empty graph data" do
      expect(document.graph_packages).to eq([])
      expect(document.workspace_members).to eq([])
    end
  end

  context "with a malformed package container" do
    let(:content) { "package = false" }

    it "rejects the container instead of returning an apparently complete graph" do
      expect { document.graph_packages }.to raise_error(TypeError, /uv.lock.*package.*array/)
    end
  end

  context "with invalid TOML" do
    let(:content) { "not valid {{{" }

    it "leaves syntax errors for the caller to handle" do
      expect { document }.to raise_error(TomlRB::ParseError)
    end
  end

  describe "#each_dependency" do
    let(:content) do
      <<~TOML
        package = [
          false,
          { name = false, version = "1" },
          { name = "same", version = "1" },
          { name = "same", version = "1" },
          { name = "invalid", version = 2 },
          { name = "after", version = "3" },
        ]
      TOML
    end

    it "yields valid occurrences before a later consumed-field failure" do
      packages = []
      expect { document.each_dependency { |package| packages << [package.name, package.version] } }
        .to raise_error(TypeError, /uv.lock.*package.*version.*string/)
      expect(packages).to eq([%w(same 1), %w(same 1)])
    end
  end

  describe "#resolution_packages" do
    let(:content) do
      <<~TOML
        package = [
          "ignored",
          { name = "same", version = "1" },
          { name = "same", version = "1" },
          { name = "same", version = "invalid" },
          { name = "missing" },
          { version = "2" },
        ]
      TOML
    end

    it "retains duplicate occurrences and leaves version syntax to the resolver" do
      expect(document.resolution_packages.map { |package| [package.name, package.version] })
        .to eq([%w(same 1), %w(same 1), %w(same invalid)])
    end

    context "with false fields" do
      let(:content) { 'package = [{ name = false, version = "1" }]' }

      it "rejects the field that the dependency parser skips" do
        expect { document.resolution_packages }.to raise_error(TypeError, /uv.lock.*package.*name.*string/)
      end
    end
  end
end
