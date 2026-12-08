# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/bazel/file_fetcher/bzl_file_fetcher"

RSpec.describe Dependabot::Bazel::FileFetcher::BzlFileFetcher do
  extend T::Sig

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(Dependabot::Bazel::FileFetcher) }
  let(:fetcher) { instance_double(Dependabot::Bazel::FileFetcher) }
  sig { returns(Dependabot::DependencyFile) }
  let(:module_file) do
    Dependabot::DependencyFile.new(
      name: "MODULE.bazel",
      content: module_content
    )
  end
  sig { returns(String) }
  let(:module_content) { "" }
  sig { returns(Dependabot::Bazel::FileFetcher::BzlFileFetcher) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  let(:bzl_file_fetcher) do
    described_class.new(source_file: module_file, fetcher: fetcher)
  end
  # rubocop:enable RSpec/ScatteredLet

  describe "#fetch_bzl_files" do
    it "resolves relative loads in the root BUILD package" do
      build_file = Dependabot::DependencyFile.new(name: "BUILD.bazel", content: 'load(":defs.bzl", "helper")')
      defs_bzl = Dependabot::DependencyFile.new(name: "defs.bzl", content: "")
      allow(fetcher).to receive(:fetch_file_if_present).with("defs.bzl").and_return(defs_bzl)

      files = described_class.new(source_file: build_file, fetcher: fetcher).fetch_bzl_files

      expect(files.map(&:name)).to eq(["defs.bzl"])
    end

    context "with a nested unbound module extension" do
      sig { returns(String) }
      let(:module_content) { 'use_repo(use_extension("""//tools:extensions.bzl""", "ext"), "repo")' }

      it "fetches the nested extension and tracks its package" do
        extension = Dependabot::DependencyFile.new(name: "tools/extensions.bzl", content: "")
        allow(fetcher).to receive(:fetch_file_if_present).with("tools/extensions.bzl").and_return(extension)

        expect(bzl_file_fetcher.fetch_bzl_files.map(&:name)).to eq(["tools/extensions.bzl"])
        expect(bzl_file_fetcher.package_directories).to contain_exactly("tools")
      end
    end

    context "with a docstring before a load in an extension" do
      sig { returns(String) }
      let(:module_content) { 'use_extension("//tools:extensions.bzl", "ext")' }

      it "does not let documented calls consume real loads" do
        extension = Dependabot::DependencyFile.new(
          name: "tools/extensions.bzl",
          content: <<~BZL
            """Usage: helper(
            load("//missing:fake.bzl", "fake")
            """
            load("//lib:defs.bzl", "helper")
          BZL
        )
        defs_bzl = Dependabot::DependencyFile.new(name: "lib/defs.bzl", content: "")
        allow(fetcher).to receive(:fetch_file_if_present).with("tools/extensions.bzl").and_return(extension)
        allow(fetcher).to receive(:fetch_file_if_present).with("lib/defs.bzl").and_return(defs_bzl)

        expect(bzl_file_fetcher.fetch_bzl_files.map(&:name)).to contain_exactly("tools/extensions.bzl", "lib/defs.bzl")
      end
    end

    context "with use_extension pointing to a .bzl file" do
      sig { returns(String) }
      let(:module_content) do
        <<~BAZEL
          bazel_dep(name = "rules_cc", version = "0.1.1")
          my_ext = use_extension("//tools:extensions.bzl", "my_ext")
        BAZEL
      end

      it "fetches the referenced .bzl file" do
        bzl_file = Dependabot::DependencyFile.new(
          name: "tools/extensions.bzl",
          content: ""
        )
        allow(fetcher).to receive(:fetch_file_if_present).with("tools/extensions.bzl").and_return(bzl_file)

        files = bzl_file_fetcher.fetch_bzl_files
        expect(files.map(&:name)).to eq(["tools/extensions.bzl"])
      end
    end

    context "with use_repo_rule pointing to a .bzl file" do
      sig { returns(String) }
      let(:module_content) do
        <<~BAZEL
          use_repo_rule("//build:repo_rules.bzl", "my_rule")
        BAZEL
      end

      it "fetches the referenced .bzl file" do
        bzl_file = Dependabot::DependencyFile.new(
          name: "build/repo_rules.bzl",
          content: ""
        )
        allow(fetcher).to receive(:fetch_file_if_present).with("build/repo_rules.bzl").and_return(bzl_file)

        files = bzl_file_fetcher.fetch_bzl_files
        expect(files.map(&:name)).to eq(["build/repo_rules.bzl"])
      end
    end

    context "with external repo references" do
      sig { returns(String) }
      let(:module_content) do
        <<~BAZEL
          my_ext = use_extension("@rules_go//go:extensions.bzl", "go_sdk")
        BAZEL
      end

      it "ignores external repo references" do
        files = bzl_file_fetcher.fetch_bzl_files
        expect(files).to be_empty
      end
    end

    context "with the root module's apparent repository name" do
      # rubocop:disable RSpec/ScatteredLet -- These overrides replace parent fixture lets.
      sig { returns(Dependabot::Bazel::FileFetcher::BzlFileFetcher) } # rubocop:disable RSpec/DescribedClass -- Concrete type for Sorbet.
      let(:bzl_file_fetcher) do
        described_class.new(source_file: module_file, fetcher: fetcher, local_repo_names: ["example"])
      end
      sig { returns(String) }
      let(:module_content) { 'use_extension("@example//tools:extensions.bzl", "ext")' }
      # rubocop:enable RSpec/ScatteredLet

      it "fetches the label from the main repository" do
        bzl_file = Dependabot::DependencyFile.new(name: "tools/extensions.bzl", content: "")
        allow(fetcher).to receive(:fetch_file_if_present).with("tools/extensions.bzl").and_return(bzl_file)

        expect(bzl_file_fetcher.fetch_bzl_files.map(&:name)).to eq(["tools/extensions.bzl"])
      end
    end

    context "with recursive .bzl dependencies via load()" do
      sig { returns(String) }
      let(:module_content) do
        <<~BAZEL
          my_ext = use_extension("//tools:extensions.bzl", "my_ext")
        BAZEL
      end

      it "follows load() statements recursively" do
        extensions_bzl = Dependabot::DependencyFile.new(
          name: "tools/extensions.bzl",
          content: 'load("//lib:helpers.bzl", "helper_fn")'
        )
        helpers_bzl = Dependabot::DependencyFile.new(
          name: "lib/helpers.bzl",
          content: ""
        )
        allow(fetcher).to receive(:fetch_file_if_present).with("tools/extensions.bzl").and_return(extensions_bzl)
        allow(fetcher).to receive(:fetch_file_if_present).with("lib/helpers.bzl").and_return(helpers_bzl)

        files = bzl_file_fetcher.fetch_bzl_files
        expect(files.map(&:name)).to eq(["tools/extensions.bzl", "lib/helpers.bzl"])
      end
    end

    context "with circular .bzl dependencies" do
      sig { returns(String) }
      let(:module_content) do
        <<~BAZEL
          my_ext = use_extension("//a:first.bzl", "ext")
        BAZEL
      end

      it "does not loop infinitely" do
        first_bzl = Dependabot::DependencyFile.new(
          name: "a/first.bzl",
          content: 'load("//b:second.bzl", "fn")'
        )
        second_bzl = Dependabot::DependencyFile.new(
          name: "b/second.bzl",
          content: 'load("//a:first.bzl", "fn")'
        )
        allow(fetcher).to receive(:fetch_file_if_present).with("a/first.bzl").and_return(first_bzl)
        allow(fetcher).to receive(:fetch_file_if_present).with("b/second.bzl").and_return(second_bzl)

        files = bzl_file_fetcher.fetch_bzl_files
        expect(files.map(&:name)).to contain_exactly("a/first.bzl", "b/second.bzl")
      end
    end

    context "when a .bzl file cannot be fetched" do
      sig { returns(String) }
      let(:module_content) do
        <<~BAZEL
          my_ext = use_extension("//tools:missing.bzl", "ext")
        BAZEL
      end

      it "skips missing files" do
        allow(fetcher).to receive(:fetch_file_if_present).with("tools/missing.bzl").and_return(nil)

        files = bzl_file_fetcher.fetch_bzl_files
        expect(files).to be_empty
      end
    end
  end

  describe "extract_bzl_load_dependencies (via fetch_bzl_files)" do
    context "with load() statements" do
      sig { returns(String) }
      let(:module_content) do
        <<~BAZEL
          my_ext = use_extension("//tools:defs.bzl", "ext")
        BAZEL
      end

      it "extracts workspace-relative load() paths" do
        defs_bzl = Dependabot::DependencyFile.new(
          name: "tools/defs.bzl",
          content: <<~BZL
            load("//lib:utils.bzl", "util_fn")
            load(":local.bzl", "local_fn")
          BZL
        )
        utils_bzl = Dependabot::DependencyFile.new(name: "lib/utils.bzl", content: "")
        local_bzl = Dependabot::DependencyFile.new(name: "tools/local.bzl", content: "")

        allow(fetcher).to receive(:fetch_file_if_present).with("tools/defs.bzl").and_return(defs_bzl)
        allow(fetcher).to receive(:fetch_file_if_present).with("lib/utils.bzl").and_return(utils_bzl)
        allow(fetcher).to receive(:fetch_file_if_present).with("tools/local.bzl").and_return(local_bzl)

        files = bzl_file_fetcher.fetch_bzl_files
        expect(files.map(&:name)).to contain_exactly("tools/defs.bzl", "lib/utils.bzl", "tools/local.bzl")
      end
    end

    context "with Label() references" do
      sig { returns(String) }
      let(:module_content) do
        <<~BAZEL
          my_ext = use_extension("//java/kotlin-extractor:deps.bzl", "ext")
        BAZEL
      end

      it "does not follow Label() references (regression test for #13718)" do
        deps_bzl = Dependabot::DependencyFile.new(
          name: "java/kotlin-extractor/deps.bzl",
          content: <<~BZL
            load("//lib:utils.bzl", "util_fn")
            src_dir = Label("//java/kotlin-extractor:src")
            template = Label("//tools:template.txt")
          BZL
        )
        utils_bzl = Dependabot::DependencyFile.new(name: "lib/utils.bzl", content: "")

        allow(fetcher).to receive(:fetch_file_if_present).with("java/kotlin-extractor/deps.bzl").and_return(deps_bzl)
        allow(fetcher).to receive(:fetch_file_if_present).with("lib/utils.bzl").and_return(utils_bzl)

        files = bzl_file_fetcher.fetch_bzl_files
        # Should only fetch deps.bzl and the load() target, NOT the Label() targets
        expect(files.map(&:name)).to contain_exactly("java/kotlin-extractor/deps.bzl", "lib/utils.bzl")
      end
    end

    context "with external repo load() statements" do
      sig { returns(String) }
      let(:module_content) do
        <<~BAZEL
          my_ext = use_extension("//tools:defs.bzl", "ext")
        BAZEL
      end

      it "ignores external repo loads" do
        defs_bzl = Dependabot::DependencyFile.new(
          name: "tools/defs.bzl",
          content: 'load("@bazel_tools//tools/build_defs/repo:http.bzl", "http_archive")'
        )
        allow(fetcher).to receive(:fetch_file_if_present).with("tools/defs.bzl").and_return(defs_bzl)

        files = bzl_file_fetcher.fetch_bzl_files
        # Only the .bzl file itself, no external repo targets
        expect(files.map(&:name)).to eq(["tools/defs.bzl"])
      end
    end

    context "with .scl load() statements" do
      sig { returns(String) }
      let(:module_content) { 'use_extension("//tools:defs.bzl", "ext")' }

      it "fetches local .scl dependencies" do
        defs_bzl = Dependabot::DependencyFile.new(
          name: "tools/defs.bzl",
          content: 'load("//config:settings.scl", "settings")'
        )
        scl_file = Dependabot::DependencyFile.new(name: "config/settings.scl", content: "")
        allow(fetcher).to receive(:fetch_file_if_present).with("tools/defs.bzl").and_return(defs_bzl)
        allow(fetcher).to receive(:fetch_file_if_present).with("config/settings.scl").and_return(scl_file)

        expect(bzl_file_fetcher.fetch_bzl_files.map(&:name)).to contain_exactly("tools/defs.bzl", "config/settings.scl")
      end
    end

    context "when sharing traversal state between sources" do
      # rubocop:disable RSpec/ScatteredLet -- Both fetchers intentionally share this state fixture.
      sig { returns(Dependabot::Bazel::FileFetcher::BzlFileFetcher::TraversalState) }
      let(:traversal_state) do
        Dependabot::Bazel::FileFetcher::BzlFileFetcher::TraversalState.new
      end
      sig { returns(Dependabot::DependencyFile) }
      let(:second_source_file) do
        Dependabot::DependencyFile.new(name: "BUILD.bazel", content: 'load("//tools:defs.bzl", "helper")')
      end
      sig { returns(Dependabot::Bazel::FileFetcher::BzlFileFetcher) } # rubocop:disable RSpec/DescribedClass -- Concrete type for Sorbet.
      let(:second_bzl_fetcher) do
        described_class.new(source_file: second_source_file, fetcher: fetcher, traversal_state: traversal_state)
      end
      sig { returns(Dependabot::Bazel::FileFetcher::BzlFileFetcher) } # rubocop:disable RSpec/DescribedClass -- Concrete type for Sorbet.
      let(:bzl_file_fetcher) do
        described_class.new(source_file: module_file, fetcher: fetcher, traversal_state: traversal_state)
      end
      sig { returns(String) }
      let(:module_content) { 'load("//tools:defs.bzl", "helper")' }
      # rubocop:enable RSpec/ScatteredLet

      it "fetches a shared dependency only once" do
        defs_bzl = Dependabot::DependencyFile.new(name: "tools/defs.bzl", content: "")
        expect(fetcher).to receive(:fetch_file_if_present).with("tools/defs.bzl").once.and_return(defs_bzl)

        expect(bzl_file_fetcher.fetch_bzl_files.map(&:name)).to eq(["tools/defs.bzl"])
        expect(second_bzl_fetcher.fetch_bzl_files).to be_empty
      end
    end
  end

  describe "extract_bzl_file_paths" do
    context "with use_extension referencing non-.bzl paths" do
      sig { returns(String) }
      let(:module_content) do
        <<~BAZEL
          my_ext = use_extension("//tools:extensions.bzl", "ext")
          another = use_extension("//data:config", "cfg")
        BAZEL
      end

      it "only returns paths ending in .bzl" do
        bzl_file = Dependabot::DependencyFile.new(name: "tools/extensions.bzl", content: "")
        allow(fetcher).to receive(:fetch_file_if_present).with("tools/extensions.bzl").and_return(bzl_file)

        files = bzl_file_fetcher.fetch_bzl_files
        expect(files.map(&:name)).to eq(["tools/extensions.bzl"])
      end
    end
  end
end
