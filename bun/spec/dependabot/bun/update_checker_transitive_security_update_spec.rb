# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/bun"
require "support/bun_security_update_project"

RSpec.describe Dependabot::Bun::UpdateChecker do
  extend T::Sig

  sig { returns(BunSecurityUpdateProject) }
  let(:project) { BunSecurityUpdateProject.new }

  around { |example| BunSecurityUpdateProject.with_cache { example.run } }

  after { project.close }

  sig { params(lockfile: T.nilable(String)).returns(T::Hash[String, String]) }
  def installed(lockfile)
    YAML.safe_load(T.must(lockfile)).fetch("packages").transform_values(&:first)
  end

  context "with a peer-only dependency" do
    before { project.dependency_sections["test-parent"] = :peerDependencies }

    it "upgrades the parent to the first release that fixes its peer" do
      expect(project.checker.vulnerable?).to be(true)
      expect(project.checker.can_update?(requirements_to_unlock: :all)).to be(true)

      result = project.updated_files
      expect(JSON.parse(result.fetch("package.json")).fetch("dependencies")).to eq("test-parent" => "1.0.2")
      expect(result.fetch("bun.lock")).to include("test-child@1.0.1")
      expect(result.fetch("bun.lock")).not_to include("test-child@1.0.0")
    end

    it "accepts a parent that no longer requires the peer" do
      project.releases.fetch("test-parent")["1.0.2"] = {}

      result = project.updated_files
      expect(JSON.parse(result.fetch("package.json")).fetch("dependencies")).to eq("test-parent" => "1.0.2")
      expect(result.fetch("bun.lock")).not_to include("test-child")
    end

    it "explains the peer requirement when no parent release can fix it" do
      project.releases["test-parent"] = { "1.0.0" => { "test-child" => "1.0.0" } }

      expect(project.checker.can_update?(requirements_to_unlock: :all)).to be(false)
      expect(project.checker.conflicting_dependencies).to include(
        hash_including(
          "blocking_dependencies" => [
            {
              "name" => "test-parent", "version" => "1.0.0",
              "requirement" => "1.0.0", "top_level_ancestor" => "test-parent"
            }
          ]
        )
      )
    end

    it "omits peer edges from the dependency graph" do
      parser = Dependabot::Bun::FileParser.new(dependency_files: project.files, credentials: [], source: nil)
      graph = Dependabot::Bun::DependencyGrapher.new(file_parser: parser).resolved_dependencies

      expect(graph.fetch("pkg:npm/test-parent@1.0.0").dependencies).to be_empty
    end
  end

  context "with a job targeting a workspace member" do
    before do
      project.member = "apps/web"
      project.manifests["package.json"] = { name: "root", private: true, workspaces: ["apps/*"] }
      project.manifests["apps/web/package.json"] = project.manifest
    end

    it "includes a peer-only dependency declared by the member when Bun installed it" do
      project.manifest.delete(:dependencies)
      project.manifest[:peerDependencies] = { "test-child" => "1.0.0" }

      expect(project.checker.vulnerable?).to be(true)
    end

    it "upgrades a peer-only child through its parent in the member" do
      project.dependency_sections["test-parent"] = :peerDependencies

      result = project.updated_files
      expect(result.fetch("../../bun.lock")).to include("test-child@1.0.1")
      expect(result.fetch("../../bun.lock")).not_to include("test-child@1.0.0")
    end

    it "parses a peer-only child from the workspace member's ancestor lockfile" do
      project.dependency_sections["test-parent"] = :peerDependencies

      parsed = Dependabot::Bun::FileParser.new(dependency_files: project.files, credentials: [], source: nil).parse
      expect(parsed).to include(have_attributes(name: "test-child", version: "1.0.0", requirements: []))
    end

    it "updates a direct security dependency in the member and shared lockfile" do
      project.manifest[:dependencies] = { "test-child" => "1.0.0" }

      result = project.updated_files(requirements_to_unlock: :own)
      expect(result.keys).to contain_exactly("package.json", "../../bun.lock")
      expect(JSON.parse(result.fetch("package.json")).fetch("dependencies")).to eq("test-child" => "1.0.1")
      expect(result.fetch("../../bun.lock")).to include("test-child@1.0.1")
    end

    it "updates to a version that another package of the member needs once Bun looks up its dist-tag" do
      project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "1.0.2" => {} }
      project.releases["other"] = { "1.0.0" => {}, "1.1.0" => { "test-child" => "1.0.2" } }
      project.initial_versions["other"] = ["1.0.0"]
      project.initial_child_version = "1.0.0"
      project.manifest[:dependencies] = { "test-child" => "^1.0.0", "other" => "latest" }

      unlock = T.must(%i(own all).find { |level| project.checker.can_update?(requirements_to_unlock: level) })
      updates = project.checker.updated_dependencies(requirements_to_unlock: unlock)
      expect(updates).to contain_exactly(have_attributes(name: "test-child", previous_version: "1.0.0"))
      # Later releases of Bun can keep the package with the dist-tag, so expect what this one installs.
      expect(installed(project.updated_files(updates: updates)["../../bun.lock"]))
        .to include("test-child" => "test-child@#{T.must(updates.first).version}")
    end

    it "reports a parent that Bun moves because the member declares a dist-tag" do
      project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {}, "2.0.1" => {} }
      project.releases["test-parent"] = { "1.0.0" => { "test-child" => "1.0.0" }, "1.1.0" => {} }
      project.initial_versions["test-parent"] = ["1.0.0"]
      project.initial_child_version = %w(1.0.0 2.0.0)
      project.vulnerable_range = "<1.0.1 || =2.0.0"
      project.manifest[:dependencies] = { "test-parent" => "latest", "test-child" => "^2.0.0" }

      updates = project.checker.updated_dependencies(requirements_to_unlock: :all)
      expect(updates).to include(have_attributes(name: "test-parent", previous_version: "1.0.0", version: "1.1.0"))
      expect(installed(project.updated_files(updates: updates)["../../bun.lock"]).values)
        .to contain_exactly("app@workspace:apps/web", "test-parent@1.1.0", "test-child@2.0.1")
    end

    it "does not report a copy that only a sibling workspace uses" do
      project.manifest[:dependencies] = { "test-parent" => "2.0.0" }
      project.manifests["apps/api/package.json"] = { name: "api", dependencies: { "test-parent" => "1.0.0" } }

      expect(project.child.all_versions).to eq(["1.0.1"])
      expect(project.checker.vulnerable?).to be(false)
    end

    it "updates the member declaration and its ancestor lockfile only" do
      project.manifests.fetch("package.json")[:dependencies] = { "test-parent" => "2.0.0" }
      result = project.updated_files

      expect(result.keys).to contain_exactly("package.json", "../../bun.lock")
      expect(JSON.parse(result.fetch("package.json")).fetch("dependencies")).to eq("test-parent" => "1.0.2")
      expect(result.fetch("../../bun.lock")).to include("test-child@1.0.1", "test-parent@2.0.0")
      expect(result.fetch("../../bun.lock")).not_to include("test-child@1.0.0")
    end

    it "updates just the ancestor lockfile for an in-range fix" do
      project.initial_child_version = "1.0.0"
      project.releases.fetch("test-parent")["1.0.0"] = { "test-child" => "^1.0.0" }

      result = project.updated_files(requirements_to_unlock: :own)
      expect(result.keys).to eq(["../../bun.lock"])
      expect(result.fetch("../../bun.lock")).to include("test-child@1.0.1")
      expect(result.fetch("../../bun.lock")).not_to include("test-child@1.0.0")
    end

    it "keeps the root manifest's own requirement in the shared lockfile" do
      project.initial_child_version = "1.0.0"
      project.releases.fetch("test-parent")["1.0.0"] = { "test-child" => "^1.0.0" }
      project.manifests.fetch("package.json")[:dependencies] = { "test-child" => "^1.0.0" }

      lockfile = project.updated_files(requirements_to_unlock: :own).fetch("../../bun.lock")
      expect(installed(lockfile)).to include("test-child" => "test-child@1.0.1")
      expect(YAML.safe_load(lockfile).dig("workspaces", "", "dependencies")).to eq("test-child" => "^1.0.0")
    end

    it "updates a package that the member uses through another workspace" do
      project.initial_child_version = "1.0.0"
      project.releases.fetch("test-parent")["1.0.0"] = { "test-child" => "^1.0.0" }
      project.manifests.fetch("package.json")[:workspaces] = ["apps/*", "packages/*"]
      project.manifest[:dependencies] = { "lib" => "workspace:*" }
      project.manifests["packages/lib/package.json"] = { name: "lib", dependencies: { "test-parent" => "1.0.0" } }

      expect(installed(project.updated_files(requirements_to_unlock: :own)["../../bun.lock"]))
        .to include("test-child" => "test-child@1.0.1", "test-parent" => "test-parent@1.0.0")
    end

    it "updates a nested copy next to a newer one that the member declares" do
      project.initial_child_version = ["1.0.0", "2.0.1"]
      project.releases["test-child"] = { "1.0.0" => {}, "1.2.0" => {}, "2.0.1" => {}, "2.1.0" => {} }
      project.releases["test-parent"] = { "1.0.0" => { "test-child" => "^1.0.0" } }
      project.manifest[:dependencies] = { "test-child" => "^2.0.1", "test-parent" => "1.0.0" }

      nested = T.must(project.child.metadata_dependencies(:all_versions)&.find { |copy| copy.version == "1.0.0" })
      updates = project.checker_for(nested).updated_dependencies(requirements_to_unlock: :own)
      expect(updates).to contain_exactly(have_attributes(previous_version: "1.0.0", version: "1.2.0"))
      result = project.updated_files(updates: updates)
      expect(result.keys).to eq(["../../bun.lock"])
      expect(installed(result["../../bun.lock"])).to include("test-parent/test-child" => "test-child@1.2.0")
    end

    it "updates an intermediate package that the root keeps for itself" do
      project.releases["middle"] = { "1.0.0" => { "test-child" => "1.0.0" }, "1.1.0" => { "test-child" => "1.0.1" } }
      project.releases["test-parent"] = { "1.0.0" => { "middle" => "^1.0.0" } }
      project.initial_versions["middle"] = ["1.0.0"]
      project.manifests.fetch("package.json")[:dependencies] = { "middle" => "1.0.0" }

      expect(project.checker.updated_dependencies(requirements_to_unlock: :all)).to contain_exactly(
        have_attributes(name: "test-child", version: "1.0.1"), have_attributes(name: "middle", version: "1.1.0")
      )
      expect(installed(project.updated_files["../../bun.lock"]))
        .to include("middle" => "middle@1.0.0", "test-parent/middle" => "middle@1.1.0")
    end

    it "updates a member that also depends on a tarball" do
      project.releases["tool"] = { "1.0.0" => { "test-child" => "1.0.0" }, "1.0.1" => {} }
      project.manifest[:dependencies] = { "test-child" => "1.0.0", "tool" => project.archive_url("tool", "1.0.0") }

      expect(installed(project.updated_files["../../bun.lock"]))
        .to include("test-child" => "test-child@1.0.1", "tool/test-child" => "test-child@1.0.0")
    end

    it "ignores an ancestor lockfile that does not own the manifest" do
      project.manifests.fetch("package.json")[:workspaces] = ["apps/other"]
      project.manifests["apps/other/package.json"] = { name: "other", dependencies: { "test-parent" => "1.0.0" } }
      parsed = Dependabot::Bun::FileParser.new(dependency_files: project.files, credentials: [], source: nil).parse
      expect(parsed.map(&:name)).not_to include("test-child")
    end
  end

  it "updates the parent declaration and the locked child without adding a direct dependency" do
    expect(project.checker.can_update?(requirements_to_unlock: :own)).to be(false)
    expect(project.checker.can_update?(requirements_to_unlock: :all)).to be(true)

    result = project.updated_files
    expect(JSON.parse(result.fetch("package.json")).fetch("dependencies")).to eq("test-parent" => "1.0.2")
    packages = YAML.safe_load(result.fetch("bun.lock")).fetch("packages")
    expect(packages.transform_values(&:first)).to eq(
      "test-parent" => "test-parent@1.0.2", "test-child" => "test-child@1.0.1"
    )
  end

  it "finds the lowest parent release that unlocks a patched child using only bun.lock" do
    result = project.audit

    expect(result).to have_attributes(
      fix_available: true, target_version: "1.0.1", top_level_ancestors: ["test-parent"]
    )
    expect(result.fix_updates).to contain_exactly(
      have_attributes(dependency_name: "test-parent", current_version: "1.0.0", target_version: "1.0.2")
    )
  end

  context "with a pinned child under an intermediate package" do
    before do
      project.releases["test-parent"] = { "1.0.0" => { "middle" => "^1.0.0" } }
      project.releases["middle"] = { "1.0.0" => { "test-child" => "1.0.0" }, "1.0.1" => { "test-child" => "1.0.1" } }
      project.initial_versions["middle"] = ["1.0.0"]
    end

    sig { params(unlock: Symbol).void }
    def expect_intermediate_fix(unlock)
      expect(project.checker.can_update?(requirements_to_unlock: unlock)).to be(true)
      files = project.updated_files(requirements_to_unlock: unlock)
      expect(files.keys).to eq(["bun.lock"])
      expect(files.fetch("bun.lock")).to include("test-parent@1.0.0", "middle@1.0.1", "test-child@1.0.1")
      expect(files.fetch("bun.lock")).not_to include("test-child@1.0.0")
    end

    it "updates the intermediate package even when the direct parent has no new release" do
      expect_intermediate_fix(:all)
    end

    it "preserves the direct declaration when an equivalent parent release exists" do
      project.releases.fetch("test-parent")["1.0.1"] = { "middle" => "^1.0.0" }
      expect_intermediate_fix(:own)
    end

    it "can update the intermediate package with the lockfile-only strategy" do
      project.strategy = Dependabot::RequirementsUpdateStrategy::LockfileOnly
      expect_intermediate_fix(:none)
    end

    it "combines a lockfile-only path with a direct parent bump" do
      project.manifest[:dependencies] = { "test-parent" => "1.0.0", "other" => "1.0.0" }
      project.releases["other"] = { "1.0.0" => { "test-child" => "1.0.0" }, "1.0.1" => { "test-child" => "1.0.1" } }

      files = project.updated_files
      expect(JSON.parse(files.fetch("package.json")).fetch("dependencies"))
        .to eq("test-parent" => "1.0.0", "other" => "1.0.1")
      expect(files.fetch("bun.lock")).to include("middle@1.0.1", "test-child@1.0.1")
      expect(files.fetch("bun.lock")).not_to include("test-child@1.0.0")
    end

    it "reports the consumer from the latest attempted lockfile when the path changes" do
      project.releases["carrier"] = { "1.0.0" => { "test-child" => "1.0.0" } }
      project.releases["middle"] = {
        "1.0.0" => { "carrier" => "1.0.0" },
        "1.0.1" => { "test-child" => "1.0.0" }
      }

      expect(project.checker.conflicting_dependencies).to include(
        hash_including("blocking_dependencies" => [hash_including("name" => "middle", "version" => "1.0.1")])
      )
    end

    it "keeps an unrelated safe direct declaration of the intermediate package" do
      project.manifest[:dependencies] = { "test-parent" => "1.0.0", "middle" => "2.0.0" }
      project.releases.fetch("middle")["2.0.0"] = {}
      project.initial_versions["middle"] = %w(1.0.0 2.0.0)

      expect_intermediate_fix(:none)
    end

    it "can remove the child through an intermediate update without unlocking requirements" do
      project.strategy = Dependabot::RequirementsUpdateStrategy::LockfileOnly
      project.releases.fetch("middle")["1.0.1"] = {}

      expect(project.checker.can_update?(requirements_to_unlock: :none)).to be(true)
      files = project.updated_files(requirements_to_unlock: :none)
      expect(files.keys).to eq(["bun.lock"])
      expect(files.fetch("bun.lock")).to include("middle@1.0.1")
      expect(files.fetch("bun.lock")).not_to include("test-child")
    end

    it "updates the intermediate package together with its peer" do
      project.dependency_sections["middle"] = :peerDependencies

      expect(installed(project.updated_files(requirements_to_unlock: :none)["bun.lock"])).to eq(
        "middle" => "middle@1.0.1", "test-child" => "test-child@1.0.1", "test-parent" => "test-parent@1.0.0"
      )
    end

    it "keeps an optional package while updating it together with its peer" do
      project.dependency_sections.merge!("test-parent" => :optionalDependencies, "middle" => :peerDependencies)

      expect(installed(project.updated_files(requirements_to_unlock: :none)["bun.lock"])).to eq(
        "middle" => "middle@1.0.1", "test-child" => "test-child@1.0.1", "test-parent" => "test-parent@1.0.0"
      )
    end

    it "respects a rule that ignores every version of the child" do
      project.releases["middle"] = { "1.0.0" => { "test-child" => "1.0.0" }, "1.0.1" => {} }
      project.ignored_versions = [">= 0"]

      expect(project.checker.can_update?(requirements_to_unlock: :own)).to be(false)
      expect(project.checker.can_update?(requirements_to_unlock: :all)).to be(false)
    end

    it "rejects a different intermediate version even when its child is still safe" do
      project.releases.fetch("middle")["1.0.2"] = { "test-child" => "1.0.1" }
      updates = project.checker.updated_dependencies(requirements_to_unlock: :none)
      expect(updates).to include(have_attributes(name: "middle", version: "1.0.2"))

      manifest = T.must(project.files.find { |file| file.name == "package.json" })
      manifest.content = JSON.pretty_generate(project.manifest.merge(overrides: { "middle" => "1.0.1" }))

      expect { project.updated_files(requirements_to_unlock: :none) }
        .to raise_error(Dependabot::DependencyFileNotResolvable, /middle/)
    end

    it "rejects a changed resolution when replaying the intermediate update" do
      expect(project.checker.can_update?(requirements_to_unlock: :none)).to be(true)
      project.edit_manifest("package.json", overrides: { "test-parent" => { "middle" => "1.0.0" } })

      expect { project.updated_files(requirements_to_unlock: :none) }
        .to raise_error(Dependabot::DependencyFileNotResolvable, /test-child/)
    end
  end

  context "when bunfig.toml holds back new releases" do
    before { project.bunfig = "[install]\nminimumReleaseAge = 3153600000\n" }

    it "applies an in-range fix that is still inside the release age window" do
      project.initial_child_version = "1.0.0"
      project.releases.fetch("test-parent")["1.0.0"] = { "test-child" => "^1.0.0" }

      expect(project.checker.can_update?(requirements_to_unlock: :own)).to be(true)
      expect(project.updated_files(requirements_to_unlock: :own).fetch("bun.lock")).to include("test-child@1.0.1")
    end

    it "updates the parent to a release that is still inside the window" do
      expect(project.checker.can_update?(requirements_to_unlock: :all)).to be(true)
      expect(project.updated_files.fetch("bun.lock")).to include("test-parent@1.0.2", "test-child@1.0.1")
    end

    it "updates a vulnerable direct dependency" do
      project.manifest[:dependencies] = { "test-child" => "1.0.0" }

      expect(project.updated_files(requirements_to_unlock: :own).fetch("bun.lock")).to include("test-child@1.0.1")
    end

    it "still applies to version updates" do
      project.manifest[:dependencies] = { "test-child" => "1.0.0" }
      update = project.checker.updated_dependencies(requirements_to_unlock: :own).fetch(0)
      update.metadata.clear
      updater = Dependabot::Bun::FileUpdater.new(
        dependency_files: project.files,
        credentials: [],
        repo_contents_path: write_tmp_repo(project.files, tmp_dir_path: ENV.fetch("BUN_INSTALL_CACHE_DIR")),
        dependencies: [update]
      )

      expect { updater.updated_dependency_files }.to raise_error(Dependabot::DependabotError, /minimum-release-age/)
    end
  end

  context "with two parents pinning vulnerable copies at different depths" do
    before do
      project.manifest[:dependencies] = { "test-parent" => "1.0.0", "other" => "1.0.0" }
      project.releases.merge!(
        "other" => { "1.0.0" => { "middle" => "1.0.0" }, "1.0.1" => { "middle" => "1.0.1" } },
        "middle" => { "1.0.0" => { "test-child" => "1.0.0" }, "1.0.1" => { "test-child" => "1.0.1" } }
      )
    end

    it "updates both top-level parents and leaves no vulnerable child" do
      expect(project.checker.can_update?(requirements_to_unlock: :all)).to be(true)

      result = project.updated_files
      expect(JSON.parse(result.fetch("package.json")).fetch("dependencies"))
        .to eq("test-parent" => "1.0.2", "other" => "1.0.1")
      expect(YAML.safe_load(result.fetch("bun.lock")).fetch("packages").transform_values(&:first)).to eq(
        "test-parent" => "test-parent@1.0.2",
        "other" => "other@1.0.1",
        "middle" => "middle@1.0.1",
        "test-child" => "test-child@1.0.1"
      )
    end
  end

  context "with a workspace declaring the parent" do
    before do
      project.manifests["package.json"] = { name: "root", private: true, workspaces: ["apps/*"] }
      project.manifests["apps/web/package.json"] = project.manifest
    end

    it "updates only the workspace manifest and the shared lockfile" do
      result = project.updated_files
      expect(result.keys).to contain_exactly("apps/web/package.json", "bun.lock")
      expect(JSON.parse(result.fetch("apps/web/package.json")).fetch("dependencies")).to eq("test-parent" => "1.0.2")
      expect(result.fetch("bun.lock")).to include("test-child@1.0.1")
    end
  end

  context "with an override pinning the vulnerable child" do
    before { project.manifest[:overrides] = { "test-child" => "1.0.0" } }

    sig { returns(T.nilable(Symbol)) }
    def unlock_level
      %i(none own all).find { |level| project.checker.can_update?(requirements_to_unlock: level) }
    end

    sig { returns(T::Hash[String, String]) }
    def updated_files
      project.updated_files(requirements_to_unlock: T.must(unlock_level))
    end

    it "updates the override instead of the parent" do
      result = updated_files
      expect(JSON.parse(result.fetch("package.json")))
        .to include("dependencies" => { "test-parent" => "1.0.0" }, "overrides" => { "test-child" => "1.0.1" })
      expect(YAML.safe_load(result.fetch("bun.lock"))).to include("overrides" => { "test-child" => "1.0.1" })
      expect(installed(result["bun.lock"]).values).to contain_exactly("test-parent@1.0.0", "test-child@1.0.1")
    end

    it "updates the range of a resolution that doesn't allow a safe version" do
      project.initial_child_version = "1.0.2"
      project.vulnerable_range = "<1.1.0"
      project.releases["test-child"] = { "1.0.2" => {}, "1.1.0" => {}, "1.1.3" => {}, "2.0.0" => {} }
      project.manifest.delete(:overrides)
      project.manifest[:resolutions] = { "**/test-child" => "~1.0.0" }

      expect(project.checker.updated_dependencies(requirements_to_unlock: :none))
        .to contain_exactly(have_attributes(name: "test-child", version: "1.1.0", requirements: []))
      result = updated_files
      expect(JSON.parse(result.fetch("package.json"))["resolutions"]).to eq("**/test-child" => "~1.1.0")
      expect(installed(result["bun.lock"])).to include("test-child" => "test-child@1.1.0")
    end

    # Left to itself, Bun keeps the locked version, which the range of the override still allows.
    sig { params(from: String, to: String).void }
    def expect_lowest_fix(from:, to:)
      project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "1.0.2" => {}, "2.0.0" => {} }
      project.initial_child_version = "1.0.0"
      project.manifest.merge!(dependencies: { "test-child" => "^1.0.0" }, overrides: { "test-child" => from })

      result = updated_files
      expect(JSON.parse(result.fetch("package.json")))
        .to include("dependencies" => { "test-child" => "^1.0.1" }, "overrides" => { "test-child" => to })
      expect(installed(result["bun.lock"])).to eq("test-child" => "test-child@1.0.1")
    end

    it "installs the lowest fixed version if the override repeats the declared range" do
      expect_lowest_fix(from: "^1.0.0", to: "^1.0.1")
    end

    it "installs the lowest fixed version if the override refers to the declaration" do
      expect_lowest_fix(from: "$test-child", to: "$test-child")
    end

    it "installs the lowest fixed version within an upper bound" do
      expect_lowest_fix(from: "<2", to: "<2")
    end

    it "reports the version that Bun installs for a range without a lower bound" do
      project.releases["test-child"] = %w(1.0.0 1.0.1 2.0.0 3.0.0).to_h { |version| [version, {}] }
      project.initial_child_version = "1.0.0"
      project.manifest[:overrides] = { "test-child" => "<=1.0.0" }

      expect(project.checker.updated_dependencies(requirements_to_unlock: :none).map(&:version)).to eq(["1.0.1"])
      expect(installed(updated_files["bun.lock"])).to include("test-child" => "test-child@1.0.1")
    end

    it "updates a catalog that only the override uses" do
      project.manifest.merge!(
        workspaces: ["packages/*"], catalog: { "test-child" => "1.0.0" }, overrides: { "test-child" => "catalog:" }
      )

      result = updated_files
      expect(JSON.parse(result.fetch("package.json"))["catalog"]).to eq("test-child" => "1.0.1")
      expect(installed(result["bun.lock"])).to include("test-child" => "test-child@1.0.1")
    end

    it "updates it together with the dependency's own requirement" do
      project.manifest[:dependencies] = { "test-child" => "^1.0.0" }

      result = updated_files
      expect(JSON.parse(result.fetch("package.json")))
        .to include("dependencies" => { "test-child" => "^1.0.1" }, "overrides" => { "test-child" => "1.0.1" })
      expect(installed(result["bun.lock"])).to eq("test-child" => "test-child@1.0.1")
    end

    it "keeps the dependency type of a package that only has an override" do
      project.manifest[:devDependencies] = project.manifest.delete(:dependencies)

      expect(project.checker.updated_dependencies(requirements_to_unlock: :none))
        .to contain_exactly(have_attributes(name: "test-child", production?: false))
    end

    it "updates the lockfile if the override only repeats the declared range" do
      project.strategy = Dependabot::RequirementsUpdateStrategy::LockfileOnly
      project.initial_versions["test-parent"] = ["1.0.0"]
      project.manifest.merge!(
        dependencies: { "test-parent" => "^1.0.0" }, overrides: { "test-parent" => "$test-parent" }
      )

      expect(installed(updated_files["bun.lock"]).values).to contain_exactly("test-parent@1.0.2", "test-child@1.0.1")
    end

    it "leaves it alone if the strategy only allows changes to the lockfile" do
      project.strategy = Dependabot::RequirementsUpdateStrategy::LockfileOnly

      expect(unlock_level).to be_nil
    end

    context "with an ordinary update that may only change the lockfile" do
      before do
        project.vulnerable_range = nil
        project.strategy = Dependabot::RequirementsUpdateStrategy::LockfileOnly
        project.initial_child_version = "1.0.0"
        project.manifest[:dependencies] = { "test-child" => "^1.0.0" }
      end

      it "leaves the override alone" do
        expect(project.checker.can_update?(requirements_to_unlock: :none)).to be(false)
      end

      it "installs the newest version that the override allows" do
        project.releases.fetch("test-child")["1.1.0"] = {}
        project.manifest[:overrides] = { "test-child" => "~1.0.0" }

        result = project.updated_files(requirements_to_unlock: :none)
        expect(result.keys).to eq(["bun.lock"])
        expect(installed(result["bun.lock"])).to eq("test-child" => "test-child@1.0.1")
      end

      it "doesn't offer a version if the override is an alias" do
        project.manifest[:overrides] = { "test-child" => "npm:test-child@1.0.0" }

        expect(project.checker.can_update?(requirements_to_unlock: :none)).to be(false)
      end
    end

    it "doesn't promise a fix to a workspace member, which can't change the root manifest" do
      project.manifest.merge!(workspaces: ["packages/*"], dependencies: {})
      project.manifests["packages/a/package.json"] = { name: "a", dependencies: { "test-parent" => "1.0.0" } }
      project.member = "packages/a"

      expect(unlock_level).to be_nil
    end

    it "doesn't offer an ordinary update to a workspace member that the root manifest overrides" do
      project.vulnerable_range = nil
      project.manifest.merge!(workspaces: ["packages/*"], dependencies: {})
      project.manifests["packages/a/package.json"] = { name: "a", dependencies: { "test-child" => "1.0.1" } }
      project.member = "packages/a"

      expect(unlock_level).to be_nil
    end

    it "offers one if the root manifest only overrides a dependency of that package" do
      project.vulnerable_range = nil
      project.initial_child_version = "1.0.0"
      project.manifest.merge!(
        workspaces: ["packages/*"], dependencies: {}, overrides: { "test-child" => { "other" => "1.0.0" } }
      )
      project.manifests["packages/a/package.json"] = { name: "a", dependencies: { "test-child" => "1.0.0" } }
      project.member = "packages/a"

      expect(unlock_level).to eq(:own)
    end

    it "updates a workspace member to a parent that drops the overridden child" do
      project.releases.fetch("test-parent")["1.0.1"] = {}
      project.manifest.merge!(workspaces: ["packages/*"], dependencies: {})
      project.manifests["packages/a/package.json"] = { name: "a", dependencies: { "test-parent" => "1.0.0" } }
      project.member = "packages/a"

      expect(installed(updated_files["../../bun.lock"]).values)
        .to contain_exactly("a@workspace:packages/a", "test-parent@1.0.1")
    end

    it "isn't held back by an override in the manifest of a workspace member, which Bun ignores" do
      project.strategy = Dependabot::RequirementsUpdateStrategy::LockfileOnly
      project.initial_versions["test-parent"] = ["1.0.0"]
      project.manifest.merge!(workspaces: ["packages/*"], dependencies: {}, overrides: {})
      project.manifests["packages/a/package.json"] = {
        name: "a", dependencies: { "test-parent" => "^1.0.0" }, overrides: { "test-parent" => "1.0.0" }
      }
      project.member = "packages/a"

      expect(installed(project.updated_files(requirements_to_unlock: :none)["../../bun.lock"]).values)
        .to contain_exactly("a@workspace:packages/a", "test-parent@1.0.2", "test-child@1.0.1")
    end

    it "does not report a fix just because a new parent permits a safe release" do
      project.manifest[:overrides] = { "test-parent" => { "test-child" => "1.0.0" } }

      expect(project.checker.can_update?(requirements_to_unlock: :all)).to be(false)
    end
  end

  context "with an override pinning a package that requires the vulnerable child" do
    before do
      project.releases["middle"] = { "1.0.0" => { "test-child" => "1.0.0" }, "1.0.1" => { "test-child" => "^1.0.0" } }
      project.releases["test-parent"] = { "1.0.0" => { "middle" => "^1.0.0" } }
      project.manifest[:overrides] = { "middle" => "1.0.0" }
    end

    it "installs the lowest release that frees the child, within the range of the override" do
      project.releases["middle"] = {
        "1.0.0" => { "test-child" => "1.0.0" }, "1.0.1" => { "test-child" => "1.0.1" }, "2.0.0" => {}
      }
      project.initial_versions["middle"] = ["1.0.0"]
      project.manifest[:overrides] = { "middle" => "^1.0.0" }

      result = project.updated_files(requirements_to_unlock: :none)
      expect(result.keys).to eq(["bun.lock"])
      expect(installed(result["bun.lock"]).values)
        .to contain_exactly("test-parent@1.0.0", "middle@1.0.1", "test-child@1.0.1")
    end

    it "updates the direct parent instead of forcing a release on it that it doesn't support" do
      project.releases["middle"] = { "1.0.0" => { "test-child" => "1.0.0" }, "2.0.0" => {} }
      project.releases.fetch("test-parent")["1.0.1"] = {}
      project.initial_versions["test-parent"] = ["1.0.0"]

      expect(JSON.parse(project.updated_files.fetch("package.json")))
        .to include("dependencies" => { "test-parent" => "1.0.1" }, "overrides" => { "middle" => "1.0.0" })
    end

    it "updates an override that already forces a release that the direct parent doesn't support" do
      project.releases["middle"] = { "2.0.0" => { "test-child" => "1.0.0" }, "2.0.1" => { "test-child" => "1.0.1" } }
      project.manifest[:overrides] = { "middle" => "2.0.0" }

      result = project.updated_files(requirements_to_unlock: :own)
      expect(JSON.parse(result.fetch("package.json"))["overrides"]).to eq("middle" => "2.0.1")
      expect(installed(result["bun.lock"]).values)
        .to contain_exactly("test-parent@1.0.0", "middle@2.0.1", "test-child@1.0.1")
    end

    it "updates the override and the child" do
      expect(project.checker.updated_dependencies(requirements_to_unlock: :own)).to contain_exactly(
        have_attributes(name: "test-child", version: "1.0.1"), have_attributes(name: "middle", version: "1.0.1")
      )
      result = project.updated_files(requirements_to_unlock: :own)
      expect(JSON.parse(result.fetch("package.json")))
        .to include("dependencies" => { "test-parent" => "1.0.0" }, "overrides" => { "middle" => "1.0.1" })
      expect(installed(result["bun.lock"]).values)
        .to contain_exactly("test-parent@1.0.0", "middle@1.0.1", "test-child@1.0.1")
    end

    it "skips a release that still requires the vulnerable child" do
      project.releases.fetch("middle").merge!(
        "1.0.1" => { "test-child" => "1.0.0" }, "1.0.2" => { "test-child" => "1.0.1" }
      )

      result = project.updated_files(requirements_to_unlock: :own)
      expect(JSON.parse(result.fetch("package.json"))["overrides"]).to eq("middle" => "1.0.2")
    end

    it "updates it together with the requirement of a direct dependency" do
      project.manifest[:dependencies] = { "middle" => "1.0.0" }

      result = project.updated_files
      expect(JSON.parse(result.fetch("package.json")))
        .to include("dependencies" => { "middle" => "1.0.1" }, "overrides" => { "middle" => "1.0.1" })
      expect(installed(result["bun.lock"]).values).to contain_exactly("middle@1.0.1", "test-child@1.0.1")
    end
  end

  context "when the only fix removes the child" do
    before { project.releases["test-parent"] = { "1.0.0" => { "test-child" => "1.0.0" }, "1.1.0" => {} } }

    it "reports the removed child before the parent and doesn't reinstall it" do
      updates = project.checker.updated_dependencies(requirements_to_unlock: :all)
      expect(updates.map(&:name)).to eq(%w(test-child test-parent))
      expect(updates.map(&:version)).to eq([nil, "1.1.0"])
      expect(updates.first).to have_attributes(removed?: true, metadata: include(information_only: true))
      expect(project.updated_files.fetch("bun.lock")).not_to include("test-child")
    end
  end

  context "with another parent that still locks a vulnerable copy" do
    before do
      project.manifest[:dependencies] = { "test-parent" => "1.0.0", "blocked" => "1.0.0" }
      project.releases["blocked"] = { "1.0.0" => { "test-child" => "1.0.0" } }
    end

    it "rejects a partial fix" do
      expect(project.checker.can_update?(requirements_to_unlock: :all)).to be(false)
    end
  end

  context "when the smallest parent upgrade downgrades the child" do
    before do
      project.vulnerable_range = "1.0.0"
      project.releases.merge!(
        "test-child" => { "0.9.9" => {}, "1.0.0" => {}, "1.0.1" => {} },
        "test-parent" => {
          "1.0.0" => { "test-child" => "1.0.0" },
          "1.0.1" => { "test-child" => "0.9.9" },
          "1.0.2" => { "test-child" => "1.0.1" }
        }
      )
    end

    it "continues looking for a non-downgrading fix" do
      expect(project.updated_files.fetch("bun.lock")).to include("test-child@1.0.1")
    end
  end

  context "with a safe hoisted copy and a vulnerable nested copy" do
    before do
      project.manifest[:dependencies] = { "safe" => "1.0.0", "test-parent" => "1.0.0" }
      project.releases.merge!(
        "test-child" => { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {} },
        "safe" => { "1.0.0" => { "test-child" => "2.0.0" } }
      )
    end

    it "reports the replacement version without updating the unaffected parent" do
      updates = project.checker.updated_dependencies(requirements_to_unlock: :all)
      expect(project.checker.can_update?(requirements_to_unlock: :own)).to be(false)
      expect(updates.map(&:version)).to eq(%w(1.0.1 1.0.2))
      expect(project.updated_files.fetch("bun.lock")).not_to include("test-child@1.0.0")
    end
  end

  it "keeps a compatible ancestor even when it is declared before the parent" do
    project.manifest[:dependencies] = { "ancestor" => "1.0.0", "test-parent" => "1.0.0" }
    project.releases["ancestor"] = { "1.0.0" => { "test-parent" => "^1.0.0" }, "1.0.1" => {} }

    updates = project.checker.updated_dependencies(requirements_to_unlock: :all)
    expect(updates.map(&:name)).to eq(%w(test-child test-parent))
  end

  it "can remove the child even if it is already at its latest published version" do
    project.releases["test-child"] = { "1.0.0" => {} }
    project.releases["test-parent"] = { "1.0.0" => { "test-child" => "1.0.0" }, "1.0.1" => {} }

    expect(project.checker).not_to be_up_to_date
    updates = project.checker.updated_dependencies(requirements_to_unlock: :all)
    expect(updates.first).to have_attributes(removed?: true)
  end

  it "rejects a lockfile that drifted back to the vulnerable version after the audit" do
    expect(project.checker.can_update?(requirements_to_unlock: :all)).to be(true)

    manifest = project.files.find { |file| file.name == "package.json" }
    T.must(manifest).content = JSON.pretty_generate(project.manifest.merge(overrides: { "test-child" => "1.0.0" }))
    expect { project.updated_files }.to raise_error(Dependabot::DependencyFileNotResolvable, /test-child/)
  end

  it "refreshes the child in a workspace that Bun moves to a parent with a peer dependency" do
    project.vulnerable_range = "<1.2.0"
    project.releases["test-child"] = { "1.0.1" => {}, "1.1.0" => {}, "2.1.0" => {} }
    project.releases["middle"] = { "1.1.0" => { "test-child" => "^1.0.1" } }
    project.releases["test-parent"] = { "1.0.0" => { "middle" => "^1.1.0" }, "2.0.0" => {} }
    project.package_fields["test-parent@2.0.0"] = { peerDependencies: { "test-child" => "2.1.0" } }
    project.initial_child_version = "1.0.1"
    project.initial_versions["test-parent"] = ["1.0.0"]
    project.manifest[:workspaces] = ["packages/*"]
    project.manifests["packages/a/package.json"] = { name: "a", dependencies: { "test-parent" => "^1.0.0" } }

    expect(installed(project.updated_files["bun.lock"]).values)
      .to contain_exactly("a@workspace:packages/a", "test-parent@2.0.0", "test-child@2.1.0")
  end

  it "rejects a fix whose archive can't be downloaded" do
    project.missing_archives << "test-child@1.0.1"

    expect { project.updated_files }.to raise_error(Dependabot::DependencyNotFound, /test-child/)
  end

  it "skips a fixed release that the registry no longer has" do
    project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "1.0.2" => {} }
    project.manifest.merge!(dependencies: { "test-child" => "1.0.0" }, overrides: { "test-child" => "1.0.0" })
    project.files
    stub_request(:get, %r{/test-child/1\.0\.1\z}).to_return(status: 404)

    expect(project.updated_files["bun.lock"]).to include("test-child@1.0.2")
  end

  it "updates a dependency that isn't in the lockfile yet, even if an override names it" do
    project.releases["other"] = { "1.0.0" => {} }
    project.manifest.merge!(dependencies: { "other" => "1.0.0" }, overrides: { "test-child" => "^1.0.0" })
    project.edit_manifest("package.json", dependencies: { "other" => "1.0.0", "test-child" => "1.0.0" })

    expect(project.updated_files(requirements_to_unlock: :own)["bun.lock"]).to include("test-child@1.0.1")
  end

  it "respects ignored versions of the vulnerable child when updating its parent" do
    project.ignored_versions = ["1.0.1"]
    project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "1.0.2" => {} }
    project.releases.fetch("test-parent")["2.0.0"] = { "test-child" => "1.0.2" }

    updates = project.checker.updated_dependencies(requirements_to_unlock: :all)
    expect(updates.map(&:version)).to eq(%w(1.0.2 2.0.0))
  end

  it "rejects a downgrade even while another parent still needs a fix" do
    project.vulnerable_range = "1.0.0"
    project.manifest[:dependencies] = { "test-parent" => "1.0.0", "other" => "1.0.0" }
    project.releases["test-child"] = { "0.9.9" => {}, "1.0.0" => {}, "1.0.1" => {} }
    %w(test-parent other).each do |parent|
      project.releases[parent] = {
        "1.0.0" => { "test-child" => "1.0.0" },
        "1.0.1" => { "test-child" => "0.9.9" },
        "1.0.2" => { "test-child" => "1.0.1" }
      }
    end

    updates = project.checker.updated_dependencies(requirements_to_unlock: :all)
    expect(updates.map(&:version)).to eq(%w(1.0.1 1.0.2 1.0.2))
  end

  it "does not downgrade a workspace that already uses a different, safe parent" do
    project.manifest[:workspaces] = ["apps/*"]
    project.manifests["apps/web/package.json"] = { name: "web", dependencies: { "test-parent" => "2.0.0" } }

    result = project.updated_files
    expect(result.keys).to contain_exactly("package.json", "bun.lock")
    expect(JSON.parse(result.fetch("package.json")).fetch("dependencies")).to eq("test-parent" => "1.0.2")
    expect(result.fetch("bun.lock")).to include("test-parent@2.0.0", "test-parent@1.0.2")
  end

  it "updates a nested parent only in the affected scoped workspace" do
    project.manifest[:workspaces] = ["apps/*"]
    project.manifest[:dependencies] = { "test-parent" => "2.0.0" }
    project.manifests["apps/web/package.json"] = { name: "@org/web", dependencies: { "test-parent" => "1.0.0" } }

    parsed = Dependabot::Bun::FileParser.new(dependency_files: project.files, credentials: [], source: nil).parse
    parent = T.must(parsed.find { |dep| dep.name == "test-parent" })
    copies = T.must(parent.metadata_dependencies(:all_versions))
    expect(copies.select(&:top_level?).map(&:version)).to contain_exactly("1.0.0", "2.0.0")

    result = project.updated_files
    expect(result.keys).to contain_exactly("apps/web/package.json", "bun.lock")
    expect(JSON.parse(result.fetch("apps/web/package.json")).fetch("dependencies")).to eq("test-parent" => "1.0.2")
    expect(result.fetch("bun.lock")).to include("test-parent@2.0.0", "test-parent@1.0.2")
    expect(result.fetch("bun.lock")).not_to include("test-child@1.0.0")
  end

  context "with a lower safe release line and a vulnerable version within the parent range" do
    before do
      project.vulnerable_range = "2.0.0"
      project.initial_child_version = %w(1.0.0 2.0.0)
      project.manifest[:dependencies] = { "safe" => "1.0.0", "test-parent" => "1.0.0" }
      project.releases.merge!(
        "test-child" => { "1.0.0" => {}, "2.0.0" => {}, "2.0.1" => {} },
        "safe" => { "1.0.0" => { "test-child" => "1.0.0" } },
        "test-parent" => { "1.0.0" => { "test-child" => "^2.0.0" } }
      )
    end

    sig { params(unlock: Symbol).void }
    def expect_repaired_copy(unlock)
      expect(project.checker.can_update?(requirements_to_unlock: unlock)).to be(true)
      updates = project.checker.updated_dependencies(requirements_to_unlock: unlock)
      expect(updates).to contain_exactly(have_attributes(previous_version: "2.0.0", version: "2.0.1"))

      result = project.updated_files(requirements_to_unlock: unlock)
      expect(result.keys).to eq(["bun.lock"])
      expect(result.fetch("bun.lock")).to include("test-child@1.0.0", "test-child@2.0.1")
      expect(result.fetch("bun.lock")).not_to include("test-child@2.0.0")
    end

    it "reports the repaired copy without unlocking requirements" do
      expect_repaired_copy(:none)
    end

    it "reports the repaired copy when unlocking its own requirement" do
      expect_repaired_copy(:own)
    end
  end

  it "keeps the existing parent when its range already allows a fix" do
    project.initial_child_version = "1.0.0"
    project.releases.fetch("test-parent")["1.0.0"] = { "test-child" => "^1.0.0" }

    updates = project.checker.updated_dependencies(requirements_to_unlock: :own)
    expect(updates).to contain_exactly(have_attributes(name: "test-child", version: "1.0.1"))

    result = project.updated_files(requirements_to_unlock: :own)
    expect(result.keys).to eq(["bun.lock"])
    lock = YAML.safe_load(result.fetch("bun.lock"))
    expect(lock.dig("workspaces", "", "dependencies")).to eq("test-parent" => "1.0.0")
    expect(lock.fetch("packages").transform_values(&:first)).to eq(
      "test-parent" => "test-parent@1.0.0", "test-child" => "test-child@1.0.1"
    )
  end

  it "rejects a vulnerable copy reintroduced while writing an in-range fix" do
    project.initial_child_version = "1.0.0"
    project.releases.fetch("test-parent")["1.0.0"] = { "test-child" => "^1.0.0" }
    expect(project.checker.can_update?(requirements_to_unlock: :own)).to be(true)

    project.edit_manifest("package.json", overrides: { "test-parent" => { "test-child" => "1.0.0" } })
    expect { project.updated_files(requirements_to_unlock: :own) }
      .to raise_error(Dependabot::DependencyFileNotResolvable, /test-child/)
  end

  it "accepts a safe release within range even if the latest major is affected" do
    project.initial_child_version = "1.0.0"
    project.vulnerable_range = "1.0.0 || 2.0.0"
    project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {} }
    project.releases["test-parent"] = { "1.0.0" => { "test-child" => "^1.0.0" } }

    expect(project.checker.can_update?(requirements_to_unlock: :own)).to be(true)
    result = project.updated_files(requirements_to_unlock: :own)
    expect(result.keys).to eq(["bun.lock"])
    expect(result.fetch("bun.lock")).to include("test-child@1.0.1")
  end

  it "unlocks the parent when the highest allowed release is still vulnerable" do
    project.initial_child_version = "1.0.0"
    project.vulnerable_range = "<1.1.0"
    project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "1.1.0" => {} }
    project.releases["test-parent"] = {
      "1.0.0" => { "test-child" => "~1.0.0" },
      "1.0.1" => { "test-child" => "^1.1.0" }
    }

    expect(project.checker.can_update?(requirements_to_unlock: :own)).to be(false)
    expect(project.updated_files.fetch("bun.lock")).to include("test-child@1.1.0")
  end

  it "rejects a downgrade or ignored release even when another parent already installs it" do
    project.vulnerable_range = "1.0.0"
    project.ignored_versions = ["1.0.1"]
    project.manifest[:dependencies] = { "test-parent" => "1.0.0", "older" => "1.0.0", "newer" => "1.0.0" }
    project.releases.merge!(
      "test-child" => { "0.9.9" => {}, "1.0.0" => {}, "1.0.1" => {}, "1.0.2" => {} },
      "older" => { "1.0.0" => { "test-child" => "0.9.9" } },
      "newer" => { "1.0.0" => { "test-child" => "1.0.1" } },
      "test-parent" => {
        "1.0.0" => { "test-child" => "1.0.0" },
        "1.0.1" => { "test-child" => "0.9.9" },
        "1.0.2" => { "test-child" => "1.0.1" },
        "1.0.3" => { "test-child" => "1.0.2" }
      }
    )

    updates = project.checker.updated_dependencies(requirements_to_unlock: :all)
    expect(updates.map(&:version)).to eq(%w(1.0.2 1.0.3))
    expect(project.advisories.fetch(0).fixed_by?(updates.fetch(0))).to be(true)
  end

  it "explains which parent and ancestor still require an affected copy" do
    project.releases["test-parent"] = { "1.0.0" => { "middle" => "1.0.0" } }
    project.releases["middle"] = { "1.0.0" => { "test-child" => "1.0.0" } }

    expect(project.checker.can_update?(requirements_to_unlock: :all)).to be(false)
    expect(project.checker.conflicting_dependencies).to include(
      hash_including(
        "blocking_dependencies" => [
          { "name" => "middle", "version" => "1.0.0", "requirement" => "1.0.0", "top_level_ancestor" => "test-parent" }
        ]
      )
    )
  end

  it "fixes vulnerable copies on two release lines regardless of advisory range order" do
    project.vulnerable_range = "2.0.0 || 1.0.0"
    project.manifest[:dependencies] = { "test-parent" => "1.0.0", "other" => "1.0.0" }
    project.releases.merge!(
      "test-child" => { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {}, "2.0.1" => {} },
      "other" => { "1.0.0" => { "test-child" => "2.0.0" }, "1.0.1" => { "test-child" => "2.0.1" } }
    )

    lock = project.updated_files.fetch("bun.lock")
    expect(lock).to include("test-child@1.0.1", "test-child@2.0.1")
    expect(lock).not_to include("test-child@1.0.0")
    expect(lock).not_to include("test-child@2.0.0")
  end

  it "fixes the nested version while preserving a safe direct declaration of the same package" do
    project.manifest[:dependencies] = { "test-child" => "2.0.0", "test-parent" => "1.0.0" }
    project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {} }

    expect(project.checker).not_to be_up_to_date
    expect(project.checker.can_update?(requirements_to_unlock: :own)).to be(false)
    updates = project.checker.updated_dependencies(requirements_to_unlock: :all)
    expect(project.advisories.fetch(0).fixed_by?(updates.fetch(0))).to be(true)
    result = project.updated_files
    expect(JSON.parse(result.fetch("package.json")).fetch("dependencies"))
      .to eq("test-child" => "2.0.0", "test-parent" => "1.0.2")
    expect(result.fetch("bun.lock")).to include("test-child@1.0.1", "test-child@2.0.0")
    expect(result.fetch("bun.lock")).not_to include("test-child@1.0.0")
  end

  it "refreshes the nested version within its range when the direct declaration is safe" do
    project.manifest[:dependencies] = { "test-child" => "2.0.0", "test-parent" => "1.0.0" }
    project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {} }
    project.releases["test-parent"] = { "1.0.0" => { "test-child" => "^1.0.0" } }
    project.initial_child_version = ["1.0.0", "2.0.0"]

    expect(project.checker.can_update?(requirements_to_unlock: :own)).to be(true)
    result = project.updated_files(requirements_to_unlock: :own)
    expect(result.keys).to eq(["bun.lock"])
    expect(installed(result["bun.lock"])).to eq(
      "test-child" => "test-child@2.0.0",
      "test-parent" => "test-parent@1.0.0",
      "test-parent/test-child" => "test-child@1.0.1"
    )
  end

  it "combines an in-range refresh for one parent with a new release of another" do
    project.initial_child_version = "1.0.0"
    project.manifest[:dependencies] = { "ranged" => "1.0.0", "test-parent" => "1.0.0" }
    project.releases["ranged"] = { "1.0.0" => { "test-child" => "^1.0.0" }, "1.0.1" => { "test-child" => "^1.0.1" } }

    result = project.updated_files
    expect(JSON.parse(result.fetch("package.json")).fetch("dependencies"))
      .to eq("ranged" => "1.0.0", "test-parent" => "1.0.2")
    expect(installed(result["bun.lock"])).to eq(
      "ranged" => "ranged@1.0.0", "test-child" => "test-child@1.0.1", "test-parent" => "test-parent@1.0.2"
    )
  end

  it "refreshes the child after a parent release relaxes its pin" do
    project.releases.fetch("test-parent")["1.0.1"] = { "test-child" => "^1.0.0" }

    result = project.updated_files
    expect(JSON.parse(result.fetch("package.json")).fetch("dependencies")).to eq("test-parent" => "1.0.1")
    expect(installed(result["bun.lock"]))
      .to eq("test-child" => "test-child@1.0.1", "test-parent" => "test-parent@1.0.1")
  end

  it "refreshes an intermediate package after a parent release relaxes its pin" do
    project.releases["test-parent"] = { "1.0.0" => { "middle" => "1.0.0" }, "1.0.1" => { "middle" => "^1.0.0" } }
    project.releases["middle"] = { "1.0.0" => { "test-child" => "1.0.0" }, "1.0.1" => { "test-child" => "1.0.1" } }

    expect(installed(project.updated_files["bun.lock"])).to eq(
      "middle" => "middle@1.0.1", "test-child" => "test-child@1.0.1", "test-parent" => "test-parent@1.0.1"
    )
  end

  it "leaves an unaffected copy alone when a new parent release is enough" do
    project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {}, "2.1.0" => {} }
    project.releases["other"] = { "1.0.0" => { "test-child" => "^2.0.0" } }
    project.manifest[:dependencies] = { "other" => "1.0.0", "test-parent" => "1.0.0" }
    project.initial_child_version = ["1.0.0", "2.0.0"]

    expect(project.updated_files["bun.lock"]).to include("test-child@1.0.1", "test-child@2.0.0")
  end

  it "keeps the updated packages of a development dependency in its dependency type" do
    project.initial_child_version = "1.0.0"
    project.releases["test-parent"] = { "1.0.0" => { "middle" => "^1.0.0" } }
    project.releases["middle"] = { "1.0.0" => { "test-child" => "1.0.0" }, "1.0.1" => { "test-child" => "1.0.1" } }
    project.initial_versions["middle"] = ["1.0.0"]
    project.manifest[:devDependencies] = project.manifest.delete(:dependencies)

    updates = project.checker.updated_dependencies(requirements_to_unlock: :all)
    expect(updates.map(&:name)).to eq(%w(test-child middle))
    expect(updates).to all(have_attributes(production?: false))
  end

  it "updates only the intermediate package that the fix needs" do
    project.releases["test-parent"] = { "1.0.0" => { "outer" => "^1.0.0" } }
    project.releases["outer"] = { "1.0.0" => { "middle" => "^1.0.0" }, "1.5.0" => { "middle" => "^1.0.0" } }
    project.releases["middle"] = { "1.0.0" => { "test-child" => "1.0.0" }, "1.0.1" => { "test-child" => "1.0.1" } }
    project.initial_versions.merge!("middle" => ["1.0.0"], "outer" => ["1.0.0"])

    expect(installed(project.updated_files(requirements_to_unlock: :own)["bun.lock"])).to eq(
      "middle" => "middle@1.0.1",
      "outer" => "outer@1.0.0",
      "test-child" => "test-child@1.0.1",
      "test-parent" => "test-parent@1.0.0"
    )
  end

  it "accepts a parent whose new dependency uses an older, unaffected release of the child" do
    project.vulnerable_range = "2.0.0"
    project.releases["test-child"] = { "1.0.0" => {}, "2.0.0" => {}, "2.0.1" => {} }
    project.releases["extra"] = { "1.0.0" => { "test-child" => "1.0.0" } }
    project.releases["test-parent"] = {
      "1.0.0" => { "test-child" => "2.0.0" }, "1.0.1" => { "test-child" => "2.0.1", "extra" => "1.0.0" }
    }

    expect(installed(project.updated_files["bun.lock"])).to eq(
      "extra" => "extra@1.0.0",
      "extra/test-child" => "test-child@1.0.0",
      "test-child" => "test-child@2.0.1",
      "test-parent" => "test-parent@1.0.1"
    )
  end

  it "rejects a parent whose new dependency downgrades the child" do
    project.vulnerable_range = "1.0.0"
    project.releases["test-child"] = { "0.9.0" => {}, "1.0.0" => {}, "1.0.1" => {} }
    project.releases["middle"] = { "1.0.0" => { "test-child" => "0.9.0" } }
    project.releases.fetch("test-parent")["1.0.1"] = { "middle" => "1.0.0" }

    expect(installed(project.updated_files["bun.lock"]))
      .to eq("test-child" => "test-child@1.0.1", "test-parent" => "test-parent@1.0.2")
  end

  it "names the blocking package when Bun can install the project but not refresh the child" do
    project.releases["test-parent"] = { "1.0.0" => { "test-child" => "1.0.0" } }
    allow(Dependabot::Bun::Helpers).to receive(:update_subdependency)
      .and_raise(Dependabot::SharedHelpers::HelperSubprocessFailed.new(message: "failed to resolve", error_context: {}))

    expect(project.audit).to have_attributes(
      fix_available: false, blocking_dependencies: [have_attributes(name: "test-parent", version: "1.0.0")]
    )
  end

  it "reports a project that Bun can't resolve instead of blaming its packages" do
    manifest = T.must(project.files.find { |file| file.name == "package.json" })
    manifest.content = JSON.generate(project.manifest.merge(workspaces: ["apps/missing"]))

    expect { project.checker.can_update?(requirements_to_unlock: :all) }
      .to raise_error(Dependabot::DependencyFileNotResolvable, %r{apps/missing})
  end

  it "keeps rejected releases out of the next update that shares the checkout" do
    project.manifest[:dependencies] = { "test-parent" => "^1.0.0", "blocked" => "1.0.0", "other" => "1.0.0" }
    project.initial_versions["test-parent"] = ["1.0.0"]
    project.releases["blocked"] = { "1.0.0" => { "test-child" => "1.0.0" } }
    project.releases["other"] = { "1.0.0" => {}, "1.0.1" => {} }
    requirement = { file: "package.json", groups: ["dependencies"], source: nil }
    other = Dependabot::Dependency.new(
      name: "other",
      package_manager: "bun",
      previous_version: "1.0.0",
      version: "1.0.1",
      previous_requirements: [requirement.merge(requirement: "1.0.0")],
      requirements: [requirement.merge(requirement: "1.0.1")]
    )
    checkout = write_tmp_repo(project.files, tmp_dir_path: ENV.fetch("BUN_INSTALL_CACHE_DIR"))
    checker = described_class.new(
      dependency_files: project.files,
      credentials: [],
      dependency: project.child,
      security_advisories: project.advisories,
      repo_contents_path: checkout
    )

    Dependabot::Workspace.setup(repo_contents_path: checkout, directory: "/")
    expect(checker.can_update?(requirements_to_unlock: :all)).to be(false)
    files = Dependabot::Bun::FileUpdater.new(
      dependency_files: project.files, credentials: [], repo_contents_path: checkout, dependencies: [other]
    ).updated_dependency_files

    expect(installed(files.find { |file| file.name == "bun.lock" }&.content)).to eq(
      "blocked" => "blocked@1.0.0",
      "other" => "other@1.0.1",
      "test-child" => "test-child@1.0.0",
      "test-parent" => "test-parent@1.0.0"
    )
  ensure
    Dependabot::Workspace.cleanup!
  end

  it "does not accept an ignored in-range update even if a newer major is available" do
    project.initial_child_version = "1.0.0"
    project.ignored_versions = ["1.0.1"]
    project.releases.fetch("test-parent")["1.0.0"] = { "test-child" => "^1.0.0" }
    project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {} }

    expect(project.checker.can_update?(requirements_to_unlock: :own)).to be(false)
  end

  it "updates an in-range child in a group with an unrelated direct dependency" do
    project.initial_child_version = "1.0.0"
    project.manifest[:dependencies] = { "test-parent" => "1.0.0", "other" => "1.0.0" }
    project.releases.fetch("test-parent")["1.0.0"] = { "test-child" => "^1.0.0" }
    project.releases["other"] = { "1.0.0" => {}, "1.0.1" => {} }
    requirement = { file: "package.json", groups: ["dependencies"], source: nil }
    other = Dependabot::Dependency.new(
      name: "other",
      package_manager: "bun",
      previous_version: "1.0.0",
      version: "1.0.1",
      previous_requirements: [requirement.merge(requirement: "1.0.0")],
      requirements: [requirement.merge(requirement: "1.0.1")]
    )

    result = project.updated_files(requirements_to_unlock: :own, extra: [other])
    expect(JSON.parse(result.fetch("package.json")).fetch("dependencies"))
      .to eq("test-parent" => "1.0.0", "other" => "1.0.1")
    expect(result.fetch("bun.lock")).to include("test-child@1.0.1", "other@1.0.1")
    expect(result.fetch("bun.lock")).not_to include("test-child@1.0.0")
  end

  context "with a direct dependency with an exact peer" do
    before do
      project.manifest[:dependencies] = { "test-child" => "1.0.0", "test-parent" => "1.0.0" }
      project.dependency_sections["test-parent"] = :peerDependencies
    end

    it "updates the parent to the first peer range accepting the fixed direct dependency" do
      project.releases.fetch("test-parent")["1.0.2"] = { "test-child" => "^1.0.1" }

      result = project.updated_files
      expect(JSON.parse(result.fetch("package.json")).fetch("dependencies"))
        .to eq("test-child" => "1.0.1", "test-parent" => "1.0.2")
      expect(result.fetch("bun.lock")).to include("test-child@1.0.1", "test-parent@1.0.2")
      expect(result.fetch("bun.lock")).not_to include("test-child@1.0.0")
    end

    it "checks the peer constraint even if the same parent also declares a regular dependency" do
      project.extra_dependencies["test-parent"] = { "test-child" => "^1.0.0" }

      result = project.updated_files
      expect(result.fetch("bun.lock")).to include("test-child@1.0.1", "test-parent@1.0.2")
    end

    it "updates the parent together with its override" do
      project.manifest[:overrides] = { "test-parent" => "1.0.0" }

      expect(JSON.parse(project.updated_files.fetch("package.json"))).to include(
        "dependencies" => { "test-child" => "1.0.1", "test-parent" => "1.0.2" },
        "overrides" => { "test-parent" => "1.0.2" }
      )
    end

    it "leaves the parent alone when an override keeps its version" do
      project.manifest[:overrides] = { "test-parent" => "npm:test-parent@1.0.0" }

      expect(project.checker.updated_dependencies(requirements_to_unlock: :all).map(&:name)).to eq(["test-child"])
    end

    it "still fixes the direct dependency when no parent accepts the new version" do
      project.releases["test-parent"] = {
        "1.0.0" => { "test-child" => "1.0.0" },
        "1.0.1" => { "test-child" => "1.0.0" }
      }

      result = project.updated_files
      expect(JSON.parse(result.fetch("package.json")).fetch("dependencies"))
        .to eq("test-child" => "1.0.1", "test-parent" => "1.0.0")
      expect(result.fetch("bun.lock")).not_to include("test-child@1.0.0")
    end
  end

  it "names the direct alias declaration when an npm alias pins the vulnerable package" do
    project.manifest[:dependencies] = { "x" => "npm:test-child@1.0.0" }

    expect(project.checker.can_update?(requirements_to_unlock: :all)).to be(false)
    expect(project.checker.conflicting_dependencies).to include(
      hash_including("explanation" => include('"x": "npm:test-child@1.0.0"', "package.json"))
    )
  end

  it "names a tarball that pins the vulnerable package" do
    project.releases["tool"] = { "1.0.0" => { "test-child" => "1.0.0" } }
    url = project.archive_url("tool", "1.0.0")
    project.manifest[:dependencies] = { "tool" => url }

    expect(project.checker.can_update?(requirements_to_unlock: :all)).to be(false)
    expect(project.checker.conflicting_dependencies.fetch(0)).to include(
      "blocking_dependencies" => [
        { "name" => "tool", "version" => url, "requirement" => "1.0.0", "top_level_ancestor" => "tool" }
      ]
    )
  end

  it "names the parent that pins the vulnerable package when it is installed under an alias" do
    project.manifest[:dependencies] = { "x" => "npm:test-parent@1.0.0" }

    expect(project.checker.can_update?(requirements_to_unlock: :all)).to be(false)
    expect(project.checker.conflicting_dependencies.fetch(0)).to include(
      "blocking_dependencies" => [
        {
          "name" => "test-parent", "version" => "1.0.0", "requirement" => "1.0.0", "top_level_ancestor" => "test-parent"
        }
      ]
    )
  end

  context "with a vulnerable direct dependency that is also pinned by a parent" do
    before { project.manifest[:dependencies] = { "test-child" => "1.0.0", "test-parent" => "1.0.0" } }

    it "upgrades the direct dependency and parent together without leaving a vulnerable nested copy" do
      expect(project.checker.can_update?(requirements_to_unlock: :own)).to be(false)
      result = project.updated_files
      expect(JSON.parse(result.fetch("package.json")).fetch("dependencies"))
        .to eq("test-child" => "1.0.1", "test-parent" => "1.0.2")
      expect(result.fetch("bun.lock")).not_to include("test-child@1.0.0")
    end

    it "updates only the direct dependency when the parent has no compatible upgrade" do
      project.releases["test-parent"] = { "1.0.0" => { "test-child" => "1.0.0" } }

      updates = project.checker.updated_dependencies(requirements_to_unlock: :all)
      expect(updates).to contain_exactly(have_attributes(name: "test-child", version: "1.0.1"))
      expect(installed(project.updated_files.fetch("bun.lock"))).to eq(
        "test-child" => "test-child@1.0.1",
        "test-parent" => "test-parent@1.0.0",
        "test-parent/test-child" => "test-child@1.0.0"
      )
    end

    it "repairs every other copy when one parent has no compatible upgrade" do
      project.vulnerable_range = "1.0.0 || 2.0.0"
      project.manifest[:dependencies] = { "ranged" => "1.0.0", "test-child" => "1.0.0", "test-parent" => "1.0.0" }
      project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {}, "2.0.1" => {} }
      project.releases["test-parent"] = { "1.0.0" => { "test-child" => "1.0.0" } }
      project.releases["ranged"] = { "1.0.0" => { "test-child" => "^2.0.0" } }
      project.initial_child_version = ["1.0.0", "2.0.0"]

      expect(installed(project.updated_files["bun.lock"])).to include(
        "test-child" => "test-child@1.0.1",
        "ranged/test-child" => "test-child@2.0.1",
        "test-parent/test-child" => "test-child@1.0.0"
      )
    end

    it "reports both releases when the fix moves the parent's copy to another one" do
      project.initial_child_version = "1.0.0"
      project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {} }
      project.releases["test-parent"] = { "1.0.0" => { "test-child" => "^2.0.0 || 1.0.0" } }

      updates = project.checker.updated_dependencies(requirements_to_unlock: :all)
      expect(updates.map(&:version)).to eq(["1.0.1", "2.0.0"])
      expect(installed(project.updated_files["bun.lock"]))
        .to include("test-child" => "test-child@1.0.1", "test-parent/test-child" => "test-child@2.0.0")
    end

    it "repeats the audited refresh even for a change that isn't among the updates" do
      project.initial_child_version = "1.0.0"
      project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {} }
      project.releases["test-parent"] = { "1.0.0" => { "test-child" => "^2.0.0 || 1.0.0" } }

      direct = project.checker.updated_dependencies(requirements_to_unlock: :all).select(&:top_level?)
      expect(installed(project.updated_files(updates: direct)["bun.lock"]))
        .to include("test-child" => "test-child@1.0.1", "test-parent/test-child" => "test-child@2.0.0")
    end

    it "installs the audited lockfile when a parent's peer range was already unmet in a workspace" do
      project.initial_child_version = "1.0.0"
      project.dependency_sections["test-parent"] = :peerDependencies
      project.releases["test-parent"] = { "1.0.0" => { "test-child" => "2.0.0" } }
      project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {} }
      project.manifests["packages/a/package.json"] = { name: "a", dependencies: project.manifest.delete(:dependencies) }
      project.manifest[:workspaces] = ["packages/*"]

      expect(installed(project.updated_files["bun.lock"])).to eq(
        "a" => "a@workspace:packages/a", "test-child" => "test-child@1.0.1", "test-parent" => "test-parent@1.0.0"
      )
    end

    it "updates the parent even if a refresh moves another workspace to a newer release" do
      project.initial_child_version = "1.0.0"
      project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "1.1.0" => {} }
      project.releases["test-parent"] = {
        "1.0.0" => { "test-child" => "1.0.0" }, "1.0.1" => { "test-child" => "^1.0.0" }
      }
      project.manifest[:workspaces] = ["packages/*"]
      project.manifests["packages/a/package.json"] = { name: "a", dependencies: { "test-child" => "^1.0.0" } }

      expect(installed(project.updated_files["bun.lock"])).to eq(
        "a" => "a@workspace:packages/a", "test-child" => "test-child@1.0.1", "test-parent" => "test-parent@1.0.1"
      )
    end

    it "reports the release that Bun locks for a direct dependency declared by its dist-tag" do
      project.initial_child_version = "1.0.0"
      project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {} }
      project.manifest[:dependencies] = { "test-child" => "latest", "test-parent" => "1.0.0" }

      updates = project.checker.updated_dependencies(requirements_to_unlock: :all)
      expect(updates).to include(have_attributes(name: "test-child", previous_version: "1.0.0", version: "2.0.0"))
      expect(installed(project.updated_files["bun.lock"])).to include("test-child" => "test-child@2.0.0")
    end

    it "chooses the lowest allowed fix for each vulnerable release line" do
      project.vulnerable_range = "<1.0.2 || 2.0.0"
      project.ignored_versions = ["1.0.2"]
      project.releases["test-child"] = {
        "1.0.0" => {}, "1.0.1" => {}, "1.0.2" => {}, "1.0.3" => {}, "2.0.0" => {}, "2.0.1" => {}
      }
      project.releases["test-parent"] = {
        "1.0.0" => { "test-child" => "2.0.0" }, "1.0.1" => { "test-child" => "2.0.1" }
      }

      result = project.updated_files
      expect(JSON.parse(result.fetch("package.json")).fetch("dependencies"))
        .to eq("test-child" => "1.0.3", "test-parent" => "1.0.1")
      expect(result.fetch("bun.lock")).to include("test-child@1.0.3", "test-child@2.0.1")
      expect(result.fetch("bun.lock")).not_to include("test-child@2.0.0")
    end

    it "keeps the parent when its existing range allows the patched direct release" do
      project.releases["test-parent"] = { "1.0.0" => { "test-child" => "^1.0.0" } }
      project.initial_child_version = "1.0.0"

      result = project.updated_files
      expect(JSON.parse(result.fetch("package.json")).fetch("dependencies"))
        .to eq("test-child" => "1.0.1", "test-parent" => "1.0.0")
      expect(result.fetch("bun.lock")).not_to include("test-child@1.0.0")
    end

    it "still updates the direct dependency when the registry refuses to list the parent" do
      project.files
      stub_request(:get, %r{/test-parent\z}).to_return(status: 401)

      expect(installed(project.updated_files["bun.lock"])).to include(
        "test-child" => "test-child@1.0.1", "test-parent" => "test-parent@1.0.0"
      )
    end

    it "updates a direct declaration and the nested copy on another release line within their ranges" do
      project.vulnerable_range = "1.0.0 || 2.0.0"
      project.manifest[:dependencies] = { "test-child" => "^1.0.0", "test-parent" => "1.0.0" }
      project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {}, "2.0.1" => {} }
      project.releases["test-parent"] = { "1.0.0" => { "test-child" => "^2.0.0" } }
      project.initial_child_version = ["1.0.0", "2.0.0"]

      expect(project.checker.updated_dependencies(requirements_to_unlock: :all)).to contain_exactly(
        have_attributes(previous_version: "1.0.0", version: "1.0.1"),
        have_attributes(previous_version: "2.0.0", version: "2.0.1")
      )
      result = project.updated_files
      expect(JSON.parse(result.fetch("package.json")).fetch("dependencies"))
        .to eq("test-child" => "^1.0.1", "test-parent" => "1.0.0")
      expect(installed(result["bun.lock"])).to eq(
        "test-child" => "test-child@1.0.1",
        "test-parent" => "test-parent@1.0.0",
        "test-parent/test-child" => "test-child@2.0.1"
      )
    end

    it "updates only the lockfile when the strategy doesn't allow new requirements" do
      project.strategy = Dependabot::RequirementsUpdateStrategy::LockfileOnly
      project.manifest[:dependencies] = { "test-child" => "^1.0.0", "test-parent" => "1.0.0" }
      project.releases["test-parent"] = { "1.0.0" => { "test-child" => "^1.0.0" } }
      project.initial_child_version = "1.0.0"

      expect(project.checker.can_update?(requirements_to_unlock: :none)).to be(true)
      result = project.updated_files(requirements_to_unlock: :none)
      expect(result.keys).to eq(["bun.lock"])
      expect(installed(result["bun.lock"])).to eq(
        "test-child" => "test-child@1.0.1", "test-parent" => "test-parent@1.0.0"
      )
    end

    context "when the strategy only allows lockfile changes" do
      before do
        project.strategy = Dependabot::RequirementsUpdateStrategy::LockfileOnly
        project.initial_child_version = "1.0.0"
      end

      it "updates the audited version even if another workspace pins a vulnerable one" do
        project.releases["test-child"] = { "0.9.0" => {}, "1.0.0" => {}, "1.0.1" => {} }
        project.initial_child_version = ["0.9.0", "1.0.0"]
        project.manifest.merge!(workspaces: ["apps/*"], dependencies: { "test-child" => "^1.0.0" })
        project.manifests["apps/web/package.json"] = { name: "web", dependencies: { "test-child" => "0.9.0" } }
        copy = T.must(project.child.metadata_dependencies(:all_versions)).find { |dep| dep.version == "1.0.0" }

        updates = project.checker_for(T.must(copy)).updated_dependencies(requirements_to_unlock: :none)
        expect(installed(project.updated_files(updates: updates)["bun.lock"]).values)
          .to contain_exactly("web@workspace:apps/web", "test-child@0.9.0", "test-child@1.0.1")
      end

      it "keeps the declared range in the lockfile when it also refreshes a nested copy" do
        project.vulnerable_range = "1.0.0 || 2.0.0"
        project.manifest[:dependencies] = { "test-child" => "^1.0.0", "test-parent" => "1.0.0" }
        project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {}, "2.0.1" => {} }
        project.releases["test-parent"] = { "1.0.0" => { "test-child" => "^2.0.0" } }
        project.initial_child_version = ["1.0.0", "2.0.0"]

        result = project.updated_files(requirements_to_unlock: :none)
        expect(result.keys).to eq(["bun.lock"])
        expect(installed(result["bun.lock"]).values)
          .to contain_exactly("test-child@1.0.1", "test-parent@1.0.0", "test-child@2.0.1")
      end

      it "updates a parent within its declared range" do
        project.initial_versions["test-parent"] = ["1.0.0"]
        project.manifest[:dependencies] = { "test-parent" => "^1.0.0" }

        updates = project.checker.updated_dependencies(requirements_to_unlock: :none)
        expect(updates).to contain_exactly(
          have_attributes(name: "test-child", version: "1.0.1"), have_attributes(name: "test-parent", version: "1.0.2")
        )
        result = project.updated_files(requirements_to_unlock: :none)
        expect(result.keys).to eq(["bun.lock"])
        expect(result.fetch("bun.lock")).to include("test-child@1.0.1", "test-parent@1.0.2")
      end

      it "updates a parent that is declared by its dist-tag" do
        project.initial_versions["test-parent"] = ["1.0.0"]
        project.manifest[:dependencies] = { "test-parent" => "latest" }

        expect(installed(project.updated_files(requirements_to_unlock: :none)["bun.lock"]))
          .to eq("test-child" => "test-child@1.0.1", "test-parent" => "test-parent@2.0.0")
      end

      it "doesn't look for a parent release outside its declared range" do
        project.manifest[:dependencies] = { "test-parent" => "1.0.0" }

        expect(Dependabot::Bun::FileUpdater::BunLockfileUpdater).to receive(:new).once.and_call_original
        expect(project.checker.can_update?(requirements_to_unlock: :none)).to be(false)
      end

      it "doesn't report a fix that only reaches the nested copy" do
        project.releases["test-parent"] = { "1.0.0" => { "test-child" => "^1.0.0" } }

        expect(project.checker.can_update?(requirements_to_unlock: :none)).to be(false)
      end

      it "updates only the member's copy when an intermediate update would keep it in place" do
        project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {} }
        project.releases["pinned"] = { "1.0.0" => { "test-child" => "1.0.0" } }
        project.releases["test-parent"] = { "1.0.0" => { "middle" => "^1.0.0" } }
        project.releases["middle"] = { "1.0.0" => { "test-child" => "*" }, "1.0.1" => { "test-child" => "^2.0.0" } }
        project.initial_versions["middle"] = ["1.0.0"]
        project.manifest.merge!(dependencies: { "pinned" => "1.0.0" }, workspaces: ["packages/*"])
        project.manifests["packages/a/package.json"] = {
          name: "a", dependencies: { "test-child" => "*", "test-parent" => "1.0.0" }
        }

        expect(installed(project.updated_files(requirements_to_unlock: :none)["bun.lock"]).values)
          .to match_array(
            %w(a@workspace:packages/a middle@1.0.0 pinned@1.0.0 test-child@1.0.0 test-child@1.0.1 test-parent@1.0.0)
          )
      end

      it "updates the declared copy even if that leaves a nested copy for each of two parents" do
        project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {} }
        project.releases["pinned"] = project.releases["other"] = { "1.0.0" => { "test-child" => "1.0.0" } }
        project.manifest[:dependencies] = { "test-child" => "^1.0.0", "pinned" => "1.0.0", "other" => "1.0.0" }

        expect(installed(project.updated_files(requirements_to_unlock: :none)["bun.lock"]))
          .to include("test-child" => "test-child@1.0.1")
      end

      it "keeps the declared copy's update while leaving out the changes that aren't needed" do
        project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {} }
        project.releases["pinned"] = project.releases["other"] = { "1.0.0" => { "test-child" => "1.0.0" } }
        project.releases["test-parent"] = { "1.0.0" => { "middle" => "^1.0.0" } }
        project.releases["middle"] = {
          "1.0.0" => { "test-child" => "1.0.0" }, "1.0.1" => { "test-child" => "1.0.1" }
        }
        project.initial_versions["middle"] = ["1.0.0"]
        project.manifest[:dependencies] = {
          "test-child" => "^1.0.0", "test-parent" => "1.0.0", "pinned" => "1.0.0", "other" => "1.0.0"
        }

        expect(installed(project.updated_files(requirements_to_unlock: :none)["bun.lock"]))
          .to include("test-child" => "test-child@1.0.1", "middle" => "middle@1.0.1")
      end

      it "doesn't update the direct dependency to a release that is still vulnerable" do
        project.vulnerable_range = "<2.0.0"
        project.manifest[:dependencies] = { "test-child" => "^1.0.0", "test-parent" => "1.0.0" }

        expect(project.checker.can_update?(requirements_to_unlock: :none)).to be(false)
      end

      it "doesn't update a safe direct dependency when only the nested copy is vulnerable" do
        project.vulnerable_range = "1.0.0"
        project.initial_child_version = ["1.0.0", "2.0.0"]
        project.manifest[:dependencies] = { "test-child" => "^2.0.0", "test-parent" => "1.0.0" }
        project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {}, "2.0.1" => {} }

        expect(project.checker.can_update?(requirements_to_unlock: :none)).to be(false)
      end

      it "updates the direct dependency within its range even if the parent pins a nested copy" do
        project.manifest[:dependencies] = { "test-child" => "^1.0.0", "test-parent" => "1.0.0" }

        expect(installed(project.updated_files(requirements_to_unlock: :none)["bun.lock"])).to eq(
          "test-child" => "test-child@1.0.1",
          "test-parent" => "test-parent@1.0.0",
          "test-parent/test-child" => "test-child@1.0.0"
        )
      end
    end
  end

  it "updates an npm alias together with the package when its range allows the fix" do
    project.initial_child_version = "1.0.0"
    project.manifest[:dependencies] = { "test-parent" => "1.0.0", "alias" => "npm:test-child@^1.0.0" }

    expect(installed(project.updated_files["bun.lock"])).to eq(
      "alias" => "test-child@1.0.1", "test-child" => "test-child@1.0.1", "test-parent" => "test-parent@1.0.2"
    )
  end

  it "reports a package that is only declared under an npm alias" do
    project.initial_child_version = "1.0.0"
    project.manifest[:dependencies] = { "alias" => "npm:test-child@^1.0.0" }

    expect(project.checker.updated_dependencies(requirements_to_unlock: :all)).to contain_exactly(
      have_attributes(name: "test-child", version: "1.0.1", informational_only?: be_falsey)
    )
    expect(installed(project.updated_files["bun.lock"])).to eq("alias" => "test-child@1.0.1")
  end

  it "leaves an npm alias of the same vulnerable version to its own declaration" do
    project.manifest[:dependencies] = { "test-child" => "1.0.0", "x" => "npm:test-child@1.0.0" }

    expect(installed(project.updated_files["bun.lock"])).to eq(
      "test-child" => "test-child@1.0.1", "x" => "test-child@1.0.0"
    )
  end

  context "with a direct dependency that two workspaces declare at different versions" do
    before do
      project.releases["test-child"] = { "0.9.0" => {}, "1.0.0" => {}, "1.0.1" => {}, "1.0.5" => {} }
      project.manifest.merge!(workspaces: ["apps/*"], dependencies: { "test-child" => "1.0.0" })
    end

    it "updates both when both are vulnerable" do
      project.manifests["apps/web/package.json"] = { name: "web", dependencies: { "test-child" => "0.9.0" } }

      result = project.updated_files
      expect(result.keys).to contain_exactly("package.json", "apps/web/package.json", "bun.lock")
      expect(installed(result["bun.lock"])).to eq(
        "test-child" => "test-child@1.0.1", "web" => "web@workspace:apps/web"
      )
    end

    it "keeps the newer version when only one is vulnerable" do
      project.manifests["apps/web/package.json"] = { name: "web", dependencies: { "test-child" => "1.0.5" } }

      result = project.updated_files
      expect(result.keys).to contain_exactly("package.json", "bun.lock")
      expect(installed(result["bun.lock"])).to eq(
        "test-child" => "test-child@1.0.1", "web" => "web@workspace:apps/web", "web/test-child" => "test-child@1.0.5"
      )
    end

    it "reports only the vulnerable version when the other one is safe" do
      project.vulnerable_range = "1.0.1"
      project.manifests["apps/web/package.json"] = { name: "web", dependencies: { "test-child" => "1.0.1" } }

      expect(project.checker.updated_dependencies(requirements_to_unlock: :all))
        .to contain_exactly(have_attributes(name: "test-child", previous_version: "1.0.1", version: "1.0.5"))
    end
  end

  it "reports the release that Bun locks for a parent declared by its dist-tag" do
    project.initial_versions["test-parent"] = ["1.0.0"]
    project.manifest[:dependencies] = { "test-parent" => "latest" }

    updates = project.checker.updated_dependencies(requirements_to_unlock: :all)
    expect(updates).to contain_exactly(
      have_attributes(name: "test-child", version: "1.0.1"), have_attributes(name: "test-parent", version: "2.0.0")
    )
    expect(installed(project.updated_files["bun.lock"])).to include("test-parent" => "test-parent@2.0.0")
  end

  it "reports the release that Bun locks for a dist-tag even if asking for it keeps the affected child" do
    project.vulnerable_range = "<1.1.0"
    project.initial_child_version = "1.0.0"
    project.releases["test-child"] = { "1.0.0" => {}, "1.2.0" => {} }
    project.releases["test-parent"] = {
      "1.0.0" => { "test-child" => "1.0.0" }, "1.1.0" => {}, "2.0.0" => { "test-child" => "^1.0.0" }
    }
    project.initial_versions["test-parent"] = ["1.0.0"]
    project.manifest[:dependencies] = { "test-parent" => "latest" }

    updates = project.checker.updated_dependencies(requirements_to_unlock: :all)
    expect(updates).to include(have_attributes(name: "test-parent", version: "2.0.0"))
    expect(installed(project.updated_files["bun.lock"]))
      .to eq("test-child" => "test-child@1.2.0", "test-parent" => "test-parent@2.0.0")
  end

  it "updates a parent that drops a child which only a workspace declares" do
    project.initial_child_version = "1.0.0"
    project.releases["test-parent"] = { "1.0.0" => { "test-child" => "1.0.0" }, "2.0.0" => {} }
    project.manifest.merge!(dependencies: {}, workspaces: ["packages/*"])
    project.manifests["packages/a/package.json"] = {
      name: "a", dependencies: { "test-parent" => "^1.0.0", "test-child" => "1.0.0" }
    }

    expect(installed(project.updated_files["bun.lock"])).to eq(
      "a" => "a@workspace:packages/a", "test-child" => "test-child@1.0.1", "test-parent" => "test-parent@2.0.0"
    )
  end

  it "doesn't refresh the child when that only makes another copy vulnerable" do
    project.vulnerable_range = "1.0.0 || 1.6.0"
    project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "1.6.0" => {} }
    project.releases["other"] = { "1.0.0" => { "test-child" => "^1.0.1" } }
    project.initial_child_version = ["1.0.0", "1.0.1"]
    project.manifest[:dependencies] = { "other" => "1.0.0", "test-parent" => "1.0.0" }

    expect(installed(project.updated_files["bun.lock"])).to eq(
      "other" => "other@1.0.0", "test-child" => "test-child@1.0.1", "test-parent" => "test-parent@1.0.2"
    )
  end

  it "accepts a parent that drops a package when an older release of it takes its place" do
    project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {}, "3.0.0" => {} }
    project.releases["middle"] = { "1.0.0" => { "test-child" => "2.0.0" }, "2.0.0" => { "test-child" => "3.0.0" } }
    project.releases["test-parent"] = {
      "1.0.0" => { "test-child" => "1.0.0", "middle" => "2.0.0" }, "1.0.1" => { "test-child" => "1.0.1" }
    }
    project.releases["unrelated"] = { "1.0.0" => { "middle" => "1.0.0" } }
    project.manifest[:dependencies] = { "test-parent" => "1.0.0", "unrelated" => "1.0.0" }

    expect(installed(project.updated_files["bun.lock"]).values).to contain_exactly(
      "middle@1.0.0", "unrelated@1.0.0", "test-child@1.0.1", "test-child@2.0.0", "test-parent@1.0.1"
    )
  end

  context "with a vulnerable package in one of two named catalogs" do
    before do
      project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {} }
      project.manifest.delete(:dependencies)
      project.manifest.merge!(
        workspaces: ["apps/*"],
        catalogs: { "old" => { "test-child" => "1.0.0" }, "new" => { "test-child" => "2.0.0" } }
      )
    end

    it "updates only that catalog when Bun hoists the affected copy" do
      project.manifests["apps/a/package.json"] = { name: "a", devDependencies: { "test-child" => "catalog:old" } }
      project.manifests["apps/b/package.json"] = { name: "b", dependencies: { "test-child" => "catalog:new" } }

      expect(JSON.parse(project.updated_files.fetch("package.json"))["catalogs"])
        .to eq("old" => { "test-child" => "1.0.1" }, "new" => { "test-child" => "2.0.0" })
    end

    it "updates a copy from the default catalog that is nested under a workspace" do
      project.manifest.merge!(
        catalog: { "test-child" => "1.0.0" }, catalogs: { "new" => { "test-child" => "2.0.0" } }
      )
      project.manifests["apps/a/package.json"] = { name: "a", dependencies: { "test-child" => "catalog:new" } }
      project.manifests["apps/b/package.json"] = { name: "b", dependencies: { "test-child" => "catalog:" } }

      expect(installed(project.updated_files["bun.lock"]).values).to contain_exactly(
        "a@workspace:apps/a", "b@workspace:apps/b", "test-child@1.0.1", "test-child@2.0.0"
      )
    end
  end

  it "updates a catalog that the lockfile doesn't mention yet" do
    project.initial_child_version = "1.0.0"
    project.releases["test-parent"] = { "1.0.0" => { "test-child" => "^1.0.0" } }
    project.manifest.merge!(dependencies: {}, workspaces: ["packages/*"])
    project.manifests["packages/a/package.json"] = {
      name: "a", dependencies: { "test-child" => "1.0.0", "test-parent" => "1.0.0" }
    }
    project.edit_manifest("package.json", catalog: { "test-child" => "1.0.0" })
    project.edit_manifest(
      "packages/a/package.json", dependencies: { "test-child" => "catalog:", "test-parent" => "1.0.0" }
    )

    result = project.updated_files
    expect(result.keys).to contain_exactly("package.json", "bun.lock")
    expect(JSON.parse(result.fetch("package.json"))["catalog"]).to eq("test-child" => "1.0.1")
    expect(installed(result["bun.lock"])).to include("test-child" => "test-child@1.0.1")
  end

  context "with a catalog that only the workspaces refer to and a lockfile-only strategy" do
    before do
      project.strategy = Dependabot::RequirementsUpdateStrategy::LockfileOnly
      project.initial_child_version = "1.0.0"
      project.initial_versions["test-parent"] = ["1.0.0"]
      project.manifest.delete(:dependencies)
      project.manifest.merge!(
        workspaces: ["packages/*"], catalog: { "test-child" => "^1.0.0", "test-parent" => "^1.0.0" }
      )
    end

    it "updates a direct dependency" do
      project.manifests["packages/a/package.json"] = { name: "a", dependencies: { "test-child" => "catalog:" } }

      result = project.updated_files(requirements_to_unlock: :none)
      expect(result.keys).to eq(["bun.lock"])
      expect(installed(result["bun.lock"])).to include("test-child" => "test-child@1.0.1")
    end

    it "updates a parent" do
      project.manifests["packages/a/package.json"] = { name: "a", dependencies: { "test-parent" => "catalog:" } }

      result = project.updated_files(requirements_to_unlock: :none)
      expect(result.keys).to eq(["bun.lock"])
      expect(installed(result["bun.lock"]))
        .to include("test-child" => "test-child@1.0.1", "test-parent" => "test-parent@1.0.2")
    end
  end

  it "reports the same affected copy when the pull request is refreshed" do
    project.vulnerable_range = "<1.0.1 || 2.0.0"
    project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {}, "2.0.1" => {} }
    project.releases["test-parent"] = { "1.0.0" => { "test-child" => "1.0.0" }, "1.0.1" => { "test-child" => "1.0.1" } }
    project.releases["other"] = { "1.0.0" => { "test-child" => "2.0.0" }, "1.0.1" => { "test-child" => "2.0.1" } }
    project.manifest[:dependencies] = { "test-parent" => "1.0.0", "other" => "1.0.0" }

    created = T.must(project.child.metadata_dependencies(:all_versions)&.first)
    refreshed = project.checker.updated_dependencies(requirements_to_unlock: :all)
    expect(refreshed.first).to have_attributes(name: "test-child", previous_version: created.version)
  end

  it "reports a parent once when several workspaces install their own copy of it" do
    project.manifest.merge!(workspaces: ["packages/*"], dependencies: { "test-parent" => "2.0.0" })
    %w(a b).each do |name|
      project.manifests["packages/#{name}/package.json"] = { name: name, dependencies: { "test-parent" => "1.0.0" } }
    end

    updates = project.checker.updated_dependencies(requirements_to_unlock: :all)
    expect(updates.map(&:name)).to eq(%w(test-child test-parent))
    expect(project.updated_files.keys)
      .to contain_exactly("packages/a/package.json", "packages/b/package.json", "bun.lock")
  end

  it "updates a direct dependency with no consumers without unlocking parents" do
    project.manifest[:dependencies] = { "test-child" => "1.0.0" }
    result = project.updated_files(requirements_to_unlock: :own)

    expect(JSON.parse(result.fetch("package.json")).fetch("dependencies")).to eq("test-child" => "1.0.1")
    expect(result.fetch("bun.lock")).to include("test-child@1.0.1")
  end

  it "updates a direct dependency even if another workspace's peer range keeps the previous version" do
    project.vulnerable_range = "<2.0.0"
    project.releases["test-child"] = { "1.0.0" => {}, "2.0.0" => {} }
    project.manifest.merge!(dependencies: {}, workspaces: ["packages/*"])
    project.manifests["packages/ui/package.json"] = { name: "ui", peerDependencies: { "test-child" => "^1.0.0" } }
    project.manifests["packages/web/package.json"] = { name: "web", dependencies: { "test-child" => "^1.0.0" } }

    expect(installed(project.updated_files["bun.lock"]).values).to contain_exactly(
      "ui@workspace:packages/ui", "web@workspace:packages/web", "test-child@1.0.0", "test-child@2.0.0"
    )
  end

  it "reports the release that Bun locks for a direct dependency without a requirement" do
    project.initial_child_version = "1.0.0"
    project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {} }
    project.manifest[:dependencies] = { "test-child" => "" }

    unlock = T.must(%i(own all).find { |level| project.checker.can_update?(requirements_to_unlock: level) })
    expect(project.checker.updated_dependencies(requirements_to_unlock: unlock))
      .to contain_exactly(have_attributes(name: "test-child", version: "2.0.0"))
    expect(installed(project.updated_files(requirements_to_unlock: unlock)["bun.lock"]))
      .to eq("test-child" => "test-child@2.0.0")
  end

  it "doesn't update a direct dependency when an override aliases the vulnerable version" do
    project.manifest.merge!(
      dependencies: { "test-child" => "1.0.0" }, overrides: { "test-child" => "npm:test-child@1.0.0" }
    )

    expect(project.checker.can_update?(requirements_to_unlock: :all)).to be(false)
    expect(project.checker.conflicting_dependencies).to contain_exactly(include("fix_available" => false))
  end

  it "rejects a direct update when an override that isn't in the lockfile yet keeps the vulnerable version" do
    project.manifest[:dependencies] = { "test-child" => "1.0.0" }
    project.edit_manifest("package.json", overrides: { "test-child" => "npm:test-child@1.0.0" })

    expect { project.updated_files(requirements_to_unlock: :own) }
      .to raise_error(Dependabot::DependencyFileNotResolvable, /differ from the selected fix/)
  end

  it "keeps an unaffected nested version when only the direct version is vulnerable" do
    project.manifest[:dependencies] = { "test-child" => "1.0.0", "test-parent" => "1.0.0" }
    project.releases["test-child"] = { "1.0.0" => {}, "1.0.1" => {}, "2.0.0" => {} }
    project.releases["test-parent"] = { "1.0.0" => { "test-child" => "2.0.0" } }

    result = project.updated_files
    expect(result.fetch("bun.lock")).to include("test-child@1.0.1", "test-child@2.0.0")
    expect(result.fetch("bun.lock")).not_to include("test-child@1.0.0")
  end

  it "updates a plain subdependency in the lockfile without adding a direct dependency" do
    project.initial_child_version = "1.0.0"
    project.releases.fetch("test-parent")["1.0.0"] = { "test-child" => "^1.0.0" }
    update = Dependabot::Dependency.new(
      name: "test-child", package_manager: "bun", previous_version: "1.0.0", version: "1.0.1", requirements: []
    )

    files = Dependabot::Bun::FileUpdater.new(
      dependency_files: project.files,
      credentials: [],
      repo_contents_path: write_tmp_repo(project.files, tmp_dir_path: ENV.fetch("BUN_INSTALL_CACHE_DIR")),
      dependencies: [update]
    ).updated_dependency_files

    expect(files.map(&:name)).to eq(["bun.lock"])
    lock = YAML.safe_load(T.must(files.fetch(0).content))
    expect(lock.dig("workspaces", "", "dependencies")).to eq("test-parent" => "1.0.0")
    expect(lock.fetch("packages").transform_values(&:first)).to eq(
      "test-parent" => "test-parent@1.0.0", "test-child" => "test-child@1.0.1"
    )
  end

  it "fixes the registry copy when a workspace shares the vulnerable package name" do
    project.manifest[:workspaces] = ["packages/*"]
    project.manifests["packages/local/package.json"] = { name: "test-child", version: "9.0.0" }

    expect(project.audit).to have_attributes(fix_available: true, target_version: "1.0.1")
    result = project.updated_files
    packages = YAML.safe_load(result.fetch("bun.lock")).fetch("packages")
    expect(packages.values.map(&:first)).to contain_exactly(
      "test-child@workspace:packages/local", "test-parent@1.0.2", "test-child@1.0.1"
    )
  end
end
