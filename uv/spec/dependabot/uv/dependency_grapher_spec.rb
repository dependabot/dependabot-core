# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/uv"

RSpec.describe Dependabot::Uv::DependencyGrapher do
  subject(:grapher) do
    Dependabot::DependencyGraphers.for_package_manager("uv").new(
      file_parser: parser
    )
  end

  let(:uv_lock_content) { fixture("dependency_grapher", "uv_lock_with_relationships.lock") }
  let(:uv_lock_file) do
    Dependabot::DependencyFile.new(
      name: "uv.lock",
      content: uv_lock_content,
      directory: "/"
    )
  end

  # The grapher itself doesn't read pyproject.toml, but FileParser requires
  # a manifest to instantiate so we include one to satisfy that constraint.
  let(:pyproject_toml) do
    Dependabot::DependencyFile.new(
      name: "pyproject.toml",
      content: fixture("pyproject_files", "uv_dependency_grapher.toml"),
      directory: "/"
    )
  end

  let(:dependency_files) { [pyproject_toml, uv_lock_file] }

  let(:parser) do
    Dependabot::FileParsers.for_package_manager("uv").new(
      dependency_files: dependency_files,
      source: nil,
      credentials: [],
      reject_external_code: false
    )
  end

  describe "#relevant_dependency_file" do
    it "returns the uv.lock" do
      expect(grapher.relevant_dependency_file).to eql(uv_lock_file)
    end

    context "when uv.lock exists in a nested path" do
      let(:nested_uv_lock_file) do
        Dependabot::DependencyFile.new(
          name: "projects/manufacturing/ops-assistant/uv.lock",
          content: uv_lock_content,
          directory: "/"
        )
      end
      let(:dependency_files) { [pyproject_toml, nested_uv_lock_file] }

      it "returns the nested uv.lock" do
        expect(grapher.relevant_dependency_file).to eql(nested_uv_lock_file)
      end
    end

    context "when uv.lock is missing" do
      let(:dependency_files) { [pyproject_toml] }

      it "raises a DependabotError" do
        expect { grapher.relevant_dependency_file }
          .to raise_error(Dependabot::DependabotError, /No uv.lock present/)
      end
    end
  end

  describe "#resolved_dependencies" do
    context "when uv.lock is missing" do
      let(:dependency_files) { [pyproject_toml] }

      it "raises a DependabotError" do
        expect { grapher.resolved_dependencies }
          .to raise_error(Dependabot::DependabotError, /No uv.lock present/)
      end
    end

    context "when uv.lock exists in a nested path" do
      let(:nested_uv_lock_file) do
        Dependabot::DependencyFile.new(
          name: "projects/manufacturing/ops-assistant/uv.lock",
          content: uv_lock_content,
          directory: "/"
        )
      end
      let(:dependency_files) { [pyproject_toml, nested_uv_lock_file] }

      it "extracts dependencies from the nested uv.lock" do
        resolved_dependencies = grapher.resolved_dependencies

        expect(resolved_dependencies).to include("pkg:pypi/flask@3.1.3")
      end
    end

    it "extracts relationships from uv.lock without shelling out" do
      expect(parser).not_to receive(:run_in_parsed_context)

      resolved_dependencies = grapher.resolved_dependencies

      expect(resolved_dependencies.fetch("pkg:pypi/flask@3.1.3").dependencies).to eq(
        [
          "pkg:pypi/blinker@1.9.0",
          "pkg:pypi/click@8.3.1",
          "pkg:pypi/itsdangerous@2.2.0",
          "pkg:pypi/jinja2@3.1.6",
          "pkg:pypi/markupsafe@3.0.3",
          "pkg:pypi/werkzeug@3.1.6"
        ]
      )
    end

    it "marks runtime direct dependencies (root `dependencies`) as direct + runtime" do
      resolved_dependencies = grapher.resolved_dependencies

      flask = resolved_dependencies.fetch("pkg:pypi/flask@3.1.3")
      expect(flask.direct).to be(true)
      expect(flask.runtime).to be(true)

      requests = resolved_dependencies.fetch("pkg:pypi/requests@2.32.5")
      expect(requests.direct).to be(true)
      expect(requests.runtime).to be(true)
    end

    it "marks dev direct dependencies (`[package.dev-dependencies]`) as direct + non-runtime" do
      resolved_dependencies = grapher.resolved_dependencies

      ruff = resolved_dependencies.fetch("pkg:pypi/ruff@0.15.4")
      expect(ruff.direct).to be(true)
      expect(ruff.runtime).to be(false)

      ty = resolved_dependencies.fetch("pkg:pypi/ty@0.0.19")
      expect(ty.direct).to be(true)
      expect(ty.runtime).to be(false)
    end

    it "marks transitive dependencies as not direct" do
      resolved_dependencies = grapher.resolved_dependencies

      markupsafe = resolved_dependencies.fetch("pkg:pypi/markupsafe@3.0.3")
      expect(markupsafe.direct).to be(false)
      expect(markupsafe.dependencies).to eq([])
    end

    context "when a development dependency is a local package" do
      let(:uv_lock_content) do
        <<~LOCK
          version = 1
          requires-python = ">=3.12"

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
        LOCK
      end

      it "does not treat its runtime dependencies as root production dependencies" do
        resolved = grapher.resolved_dependencies

        local_dev = resolved.fetch("pkg:pypi/local-dev@0.1.0")
        expect(local_dev.direct).to be(true)
        expect(local_dev.runtime).to be(false)

        runtime_only = resolved.fetch("pkg:pypi/runtime-only@1.0.0")
        expect(runtime_only.direct).to be(false)
      end
    end

    context "when dependency names use different normalized spellings" do
      let(:uv_lock_content) do
        <<~LOCK
          version = 1
          requires-python = ">=3.12"

          [[package]]
          name = "project"
          version = "0.1.0"
          source = { virtual = "." }
          dependencies = [{ name = "Foo_Bar" }]

          [[package]]
          name = "foo-bar"
          version = "1.0.0"
        LOCK
      end

      it "matches direct dependencies using PEP 503 normalized names" do
        dependency = grapher.resolved_dependencies.fetch("pkg:pypi/foo-bar@1.0.0")

        expect(dependency.direct).to be(true)
        expect(dependency.runtime).to be(true)
      end
    end

    it "includes the root project package as an indirect entry (preserving prior behaviour)" do
      # The fixture's root package is `name = "test"` with `source = { virtual = "." }`.
      resolved_dependencies = grapher.resolved_dependencies

      root = resolved_dependencies.fetch("pkg:pypi/test@0.1.0")
      expect(root.direct).to be(false)
      expect(root.runtime).to be(true)
      # Mirrors uv's `create_dependencies` in cyclonedx_json.rs (chains
      # `dependencies` + `optional-dependencies` + `dev-dependencies` into one
      # edge list).
      expect(root.dependencies).to contain_exactly(
        "pkg:pypi/flask@3.1.3",
        "pkg:pypi/requests@2.32.5",
        "pkg:pypi/ruff@0.15.4",
        "pkg:pypi/ty@0.0.19"
      )
    end

    context "when the root has `[package.optional-dependencies]` (extras)" do
      # Mirrors uv's `ExportableRequirements::from_lock` --all-extras behaviour:
      # extras-declared deps are direct-from-root, since `uv sync --all-extras`
      # would install them. The dependency graph reports what *could* be
      # installed, not what's selected for a particular sync.
      let(:uv_lock_content) do
        <<~LOCK
          version = 1
          requires-python = ">=3.12"

          [[package]]
          name = "project"
          version = "0.1.0"
          source = { virtual = "." }
          dependencies = [
              { name = "requests" },
          ]

          [package.optional-dependencies]
          aws = [
              { name = "boto3" },
          ]
          vertex = [
              { name = "google-auth" },
          ]

          [[package]]
          name = "requests"
          version = "2.32.5"
          source = { registry = "https://pypi.org/simple" }

          [[package]]
          name = "boto3"
          version = "1.42.69"
          source = { registry = "https://pypi.org/simple" }

          [[package]]
          name = "google-auth"
          version = "2.49.1"
          source = { registry = "https://pypi.org/simple" }
        LOCK
      end

      it "treats optional-dependencies on the root as direct/runtime" do
        resolved = grapher.resolved_dependencies

        boto3 = resolved.fetch("pkg:pypi/boto3@1.42.69")
        expect(boto3.direct).to be(true)
        expect(boto3.runtime).to be(true)

        google_auth = resolved.fetch("pkg:pypi/google-auth@2.49.1")
        expect(google_auth.direct).to be(true)
        expect(google_auth.runtime).to be(true)
      end
    end

    context "when a transitive package has optional-dependencies or dev-dependencies" do
      # Mirrors uv's `create_dependencies` which chains a package's
      # `dependencies`, `optional-dependencies`, and `dev-dependencies` when
      # building the SBOM dependency graph edges.
      let(:uv_lock_content) do
        <<~LOCK
          version = 1
          requires-python = ">=3.12"

          [[package]]
          name = "project"
          version = "0.1.0"
          source = { virtual = "." }
          dependencies = [
              { name = "django" },
          ]

          [[package]]
          name = "django"
          version = "5.0.0"
          source = { registry = "https://pypi.org/simple" }
          dependencies = [
              { name = "sqlparse" },
          ]

          [package.optional-dependencies]
          argon2 = [
              { name = "argon2-cffi" },
          ]

          [package.dev-dependencies]
          test = [
              { name = "pytest" },
          ]

          [[package]]
          name = "sqlparse"
          version = "0.5.0"
          source = { registry = "https://pypi.org/simple" }

          [[package]]
          name = "argon2-cffi"
          version = "23.1.0"
          source = { registry = "https://pypi.org/simple" }

          [[package]]
          name = "pytest"
          version = "8.0.0"
          source = { registry = "https://pypi.org/simple" }
        LOCK
      end

      it "records optional and dev edges from the transitive package" do
        resolved = grapher.resolved_dependencies

        django = resolved.fetch("pkg:pypi/django@5.0.0")
        expect(django.dependencies).to contain_exactly(
          "pkg:pypi/sqlparse@0.5.0",
          "pkg:pypi/argon2-cffi@23.1.0",
          "pkg:pypi/pytest@8.0.0"
        )
      end
    end

    context "when [manifest] members lists workspace members explicitly" do
      let(:uv_lock_content) do
        <<~LOCK
          version = 1
          requires-python = ">=3.12"

          [manifest]
          members = ["alpha", "beta"]

          [[package]]
          name = "alpha"
          version = "0.1.0"
          source = { editable = "packages/alpha" }
          dependencies = [
              { name = "requests" },
          ]

          [[package]]
          name = "beta"
          version = "0.2.0"
          source = { editable = "packages/beta" }
          dependencies = [
              { name = "requests" },
          ]

          [[package]]
          name = "requests"
          version = "2.32.5"
          source = { registry = "https://pypi.org/simple" }

          [[package]]
          name = "not-a-member"
          version = "0.3.0"
          source = { virtual = "." }
          dependencies = [
              { name = "requests" },
          ]
        LOCK
      end

      it "treats only the declared members as roots (ignoring local-source heuristic)" do
        resolved = grapher.resolved_dependencies

        # `requests` is a direct dep of both alpha and beta — it's direct/runtime.
        expect(resolved.fetch("pkg:pypi/requests@2.32.5").direct).to be(true)
        expect(resolved.fetch("pkg:pypi/requests@2.32.5").runtime).to be(true)

        # `not-a-member` has a virtual source but isn't in `[manifest] members`,
        # so it's treated as an ordinary (indirect) package rather than a root.
        expect(resolved.fetch("pkg:pypi/not-a-member@0.3.0").direct).to be(false)
      end
    end

    context "when a pinned package also appears as a versionless back-reference (issue #15259)" do
      # Regression test for https://github.com/dependabot/dependabot-core/issues/15259
      #
      # uv.lock records a package's resolved version only once, on its own
      # `[[package]] version = …` table. Every dependent refers back to it
      # without a version (`{ name = "authlib" }`), and the project metadata
      # only carries a `specifier` (a range, not a pin). The grapher must emit
      # exactly one versioned node for the package (from its `[[package]]`
      # table) and never an unversioned node for the back-references or the
      # `specifier` row — an unversioned node matches every advisory range and
      # produces false-positive alerts.
      #
      # The fixture is real `uv lock` output for a project requiring
      # `authlib>=1.6.12` and `starlette-authlib` (which itself requires
      # `authlib<1.8`). authlib resolves to 1.7.2 and is back-referenced
      # versionlessly by both the root and the transitive `starlette-authlib`.
      let(:uv_lock_content) { fixture("dependency_grapher", "uv_lock_versionless_backreference.lock") }

      it "emits authlib only at its locked version, with no unversioned node" do
        resolved = grapher.resolved_dependencies

        # authlib resolves to the single [[package]] version, so advisories
        # whose range is entirely below 1.7.2 no longer match.
        expect(resolved).to have_key("pkg:pypi/authlib@1.7.2")

        # No unversioned authlib node is ever emitted.
        expect(resolved.keys).not_to include("pkg:pypi/authlib")
        expect(resolved.keys.grep(%r{pkg:pypi/authlib(@|$)})).to eq(["pkg:pypi/authlib@1.7.2"])
      end

      it "resolves versionless back-references to the locked authlib version" do
        resolved = grapher.resolved_dependencies

        # The transitive dependent's versionless `{ name = "authlib" }`
        # back-reference resolves to the locked authlib version.
        expect(resolved.fetch("pkg:pypi/starlette-authlib@0.3.20").dependencies)
          .to include("pkg:pypi/authlib@1.7.2")
      end
    end

    context "with versionless roots, repeated packages, and malformed optional data" do
      let(:uv_lock_content) do
        <<~TOML
          [manifest]
          members = ["Root"]

          [[package]]
          name = "Root"
          source = { directory = false }
          dependencies = ["Foo_Bar", false, { name = false }]
          optional-dependencies = { extra = ["optional"], ignored = false }
          dev-dependencies = { test = ["Foo_Bar", "test"] }

          [[package]]
          name = "Foo_Bar"
          version = "1.0"
          dependencies = ["optional", "optional"]

          [[package]]
          name = "Foo_Bar"
          version = "2.0"
          dependencies = ["test"]

          [[package]]
          name = "optional"
          version = "1.0"
          dependencies = false

          [[package]]
          name = "test"
          version = "1.0"
          optional-dependencies = false
        TOML
      end

      it "keeps runtime precedence and aggregates edges across occurrences" do
        resolved = grapher.resolved_dependencies

        expect(resolved.keys).not_to include("pkg:pypi/root")
        %w(1.0 2.0).each do |version|
          package = resolved.fetch("pkg:pypi/foo-bar@#{version}")
          expect(package.direct).to be(true)
          expect(package.runtime).to be(true)
          expect(package.dependencies).to eq(%w(pkg:pypi/optional@1.0 pkg:pypi/test@1.0))
        end
        expect(resolved.fetch("pkg:pypi/optional@1.0").direct).to be(true)
        expect(resolved.fetch("pkg:pypi/test@1.0").runtime).to be(false)
        expect(grapher.errored_fetching_subdependencies).to be(false)
      end

      context "when membership uses a different spelling" do
        let(:uv_lock_content) { super().sub('members = ["Root"]', 'members = ["root"]') }

        it "normalizes names before root selection" do
          expect(grapher.resolved_dependencies.fetch("pkg:pypi/foo-bar@1.0").direct).to be(true)
        end
      end
    end

    context "when the package container is malformed" do
      let(:uv_lock_content) { "package = false" }

      it "records the preparation failure" do
        expect(Dependabot.logger).to receive(:error).with(/Failed to parse uv.lock for graphing/)
        expect(grapher.resolved_dependencies).to eq({})
        expect(grapher.prepared).to be(true)
        expect(grapher.errored_fetching_subdependencies).to be(true)
        expect(grapher.subdependency_error).to be_a(TypeError)
      end
    end

    context "when uv.lock is invalid TOML" do
      let(:uv_lock_content) { "not valid toml {{{" }

      it "marks subdependency fetching as errored without raising" do
        resolved_dependencies = grapher.resolved_dependencies

        expect(resolved_dependencies).to eq({})
        expect(grapher.errored_fetching_subdependencies).to be(true)
        expect(grapher.subdependency_error).to be_a(StandardError)
      end
    end
  end
end
