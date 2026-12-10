# typed: true
# frozen_string_literal: true

require "json"
require "spec_helper"
require "dependabot/dependency_file"
require "dependabot/nix/file_parser"
require_common_spec "file_parsers/shared_examples_for_file_parsers"

RSpec.describe Dependabot::Nix::FileParser do
  subject(:parser) do
    described_class.new(
      dependency_files: dependency_files,
      source: source
    )
  end

  let(:source) do
    Dependabot::Source.new(
      provider: "github",
      repo: "example/nix-project",
      directory: "/"
    )
  end

  let(:dependency_files) { [flake_nix, flake_lock] }

  let(:flake_nix) do
    Dependabot::DependencyFile.new(
      name: "flake.nix",
      content: flake_nix_content
    )
  end

  let(:flake_lock) do
    Dependabot::DependencyFile.new(
      name: "flake.lock",
      content: flake_lock_content
    )
  end

  let(:flake_nix_content) { fixture("flake.nix") }
  let(:flake_lock_content) { fixture("flake.lock") }

  def fixture(filename)
    File.read(File.join(__dir__, "fixtures", filename))
  end

  it_behaves_like "a dependency file parser"

  describe "#parse" do
    subject(:dependencies) { parser.parse }

    context "with a standard flake.lock" do
      it "returns the correct number of dependencies" do
        expect(dependencies.length).to eq(2)
      end

      it "parses nixpkgs correctly" do
        nixpkgs = dependencies.find { |d| d.name == "nixpkgs" }
        expect(nixpkgs).to be_a(Dependabot::Dependency)
        expect(nixpkgs.version).to eq("3030f185ba6a4bf4f18b87f345f104e6a6961f34")
        expect(nixpkgs.package_manager).to eq("nix")
        expect(nixpkgs.requirements).to eq(
          [{
            requirement: nil,
            file: "flake.lock",
            source: {
              type: "git",
              url: "https://github.com/NixOS/nixpkgs",
              branch: nil,
              ref: "nixos-unstable"
            },
            groups: []
          }]
        )
      end

      it "parses flake-utils correctly" do
        flake_utils = dependencies.find { |d| d.name == "flake-utils" }
        expect(flake_utils).to be_a(Dependabot::Dependency)
        expect(flake_utils.version).to eq("b1d9ab70662946ef0850d488da1c9019f3a9752a")
        expect(flake_utils.requirements).to eq(
          [{
            requirement: nil,
            file: "flake.lock",
            source: {
              type: "git",
              url: "https://github.com/numtide/flake-utils",
              branch: nil,
              ref: nil
            },
            groups: []
          }]
        )
      end
    end

    context "with a single-input flake.lock" do
      let(:flake_lock_content) { fixture("flake_single_input.lock") }

      it "returns one dependency" do
        expect(dependencies.length).to eq(1)
        expect(dependencies.first.name).to eq("nixpkgs")
      end
    end

    context "with path inputs that should be skipped" do
      let(:flake_lock_content) { fixture("flake_with_path_input.lock") }

      it "skips path-type inputs" do
        expect(dependencies.length).to eq(1)
        expect(dependencies.first.name).to eq("nixpkgs")
      end
    end

    context "with a commit-pinned (bare SHA) input that should be skipped" do
      let(:flake_lock_content) { fixture("flake_with_rev_pinned.lock") }

      it "skips inputs pinned to an immutable revision" do
        expect(dependencies.length).to eq(1)
        expect(dependencies.first.name).to eq("nixpkgs")
      end
    end

    context "with gitlab inputs" do
      let(:flake_lock_content) { fixture("flake_with_gitlab.lock") }

      it "builds gitlab URLs correctly" do
        gitlab_dep = dependencies.find { |d| d.name == "my-gitlab-dep" }
        expect(gitlab_dep.requirements.first[:source][:url])
          .to eq("https://gitlab.com/myorg/myrepo")
      end
    end

    context "with a SourceHut input" do
      let(:flake_lock_content) do
        <<~JSON
          {
            "nodes": {
              "sourcehut-dep": {
                "locked": {
                  "lastModified": 1654847660,
                  "narHash": "sha256-Mjdh3ackWoxkNBIcfXyqPlAc4mNe0EtZvb1cmgcyd+I=",
                  "owner": "~user",
                  "repo": "myrepo",
                  "rev": "old_sha_abc123",
                  "type": "sourcehut"
                },
                "original": {
                  "owner": "~user",
                  "ref": "main",
                  "repo": "myrepo",
                  "type": "sourcehut"
                }
              },
              "root": {
                "inputs": {
                  "sourcehut-dep": "sourcehut-dep"
                }
              }
            },
            "root": "root",
            "version": 7
          }
        JSON
      end

      it "uses the owner from the lockfile" do
        dependency = dependencies.find { |item| item.name == "sourcehut-dep" }

        expect(dependency.requirements.first[:source][:url])
          .to eq("https://git.sr.ht/~user/myrepo")
      end
    end

    context "with follows inputs" do
      let(:flake_lock_content) { fixture("flake_with_follows.lock") }

      it "resolves all three root inputs" do
        expect(dependencies.length).to eq(3)
        expect(dependencies.map(&:name)).to contain_exactly("nixpkgs", "flake-utils", "my-overlay")
      end

      it "resolves the overlay dependency correctly" do
        overlay = dependencies.find { |d| d.name == "my-overlay" }
        expect(overlay.version).to eq("aaaa1111bbbb2222cccc3333dddd4444eeee5555")
        expect(overlay.requirements.first[:source][:url])
          .to eq("https://github.com/example/my-overlay")
      end
    end

    context "with a root input that follows a nested input path" do
      let(:flake_lock_content) do
        <<~JSON
          {
            "nodes": {
              "parent-node": {
                "inputs": {
                  "nested": "target-node"
                },
                "locked": {
                  "rev": "parent-revision",
                  "type": "github",
                  "owner": "example",
                  "repo": "parent"
                },
                "original": {
                  "type": "github",
                  "owner": "example",
                  "repo": "parent"
                }
              },
              "target-node": {
                "locked": {
                  "rev": "target-revision",
                  "type": "gitlab",
                  "owner": "example",
                  "repo": "target"
                },
                "original": {
                  "type": "gitlab",
                  "owner": "example",
                  "repo": "target",
                  "ref": "main"
                }
              },
              "root": {
                "inputs": {
                  "alias": ["parent", "nested"],
                  "chained-alias": ["alias"],
                  "parent": "parent-node",
                  "parent-alias": ["parent"]
                }
              }
            },
            "root": "root",
            "version": 7
          }
        JSON
      end

      it "parses the followed node as the root dependency" do
        dependency = dependencies.find { |item| item.name == "alias" }

        expect(dependency.version).to eq("target-revision")
        expect(dependency.requirements.first[:source])
          .to include(
            type: "git",
            url: "https://gitlab.com/example/target",
            ref: "main"
          )
      end

      it "marks only inputs that follow a nested path" do
        metadata = dependencies.to_h { |item| [item.name, item.metadata] }

        expect(metadata).to eq(
          "alias" => { follows_upstream: true },
          "chained-alias" => { follows_upstream: true },
          "parent" => {},
          "parent-alias" => {}
        )
      end
    end

    context "with a custom host (self-hosted GitHub Enterprise)" do
      let(:flake_lock_content) { fixture("flake_with_custom_host.lock") }

      it "uses the host field in the URL" do
        dep = dependencies.find { |d| d.name == "internal-lib" }
        expect(dep.requirements.first[:source][:url])
          .to eq("https://github.corp.example.com/myteam/internal-lib")
      end
    end

    context "with a NixOS channel tarball input" do
      let(:flake_lock_content) { fixture("flake_with_tarball.lock") }

      it "parses the tarball channel input" do
        nixpkgs = dependencies.find { |d| d.name == "nixpkgs" }
        expect(nixpkgs).to be_a(Dependabot::Dependency)
        expect(nixpkgs.version).to eq("bd0ff2d3eac24699c3664d5966b9ef36f388e2ca")
        expect(nixpkgs.requirements).to eq(
          [{
            requirement: nil,
            file: "flake.lock",
            source: {
              type: "tarball",
              url: "https://channels.nixos.org/nixos-26.05/nixexprs.tar.xz",
              branch: nil,
              ref: "nixos-26.05"
            },
            groups: []
          }]
        )
      end

      it "still parses git-backed inputs alongside it" do
        expect(dependencies.map(&:name)).to contain_exactly("nixpkgs", "flake-utils")
        flake_utils = dependencies.find { |d| d.name == "flake-utils" }
        expect(flake_utils.requirements.first[:source][:type]).to eq("git")
      end
    end

    context "with a non-NixOS tarball input" do
      let(:flake_lock_content) do
        <<~JSON
          {
            "nodes": {
              "some-tarball": {
                "locked": {
                  "lastModified": 1700000000,
                  "narHash": "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
                  "rev": "1111111111111111111111111111111111111111",
                  "type": "tarball",
                  "url": "https://example.com/archive/v1.0.0.tar.gz"
                },
                "original": {
                  "type": "tarball",
                  "url": "https://example.com/archive/v1.0.0.tar.gz"
                }
              },
              "root": {
                "inputs": {
                  "some-tarball": "some-tarball"
                }
              }
            },
            "root": "root",
            "version": 7
          }
        JSON
      end

      it "skips tarball inputs that are not NixOS channels" do
        expect(dependencies).to be_empty
      end
    end

    # `inputs.nixpkgs.url = "nixpkgs/nixos-unstable"` is an indirect input: the lock keeps the registry id and ref
    # in `original` and has no url, while `locked` is the NixOS release tarball the registry resolved to.
    context "with an indirect input that the registry resolved to a NixOS release tarball" do
      let(:flake_lock_content) { fixture("flake_with_indirect_tarball.lock") }

      it "parses the input as a channel tarball dependency" do
        nixpkgs = dependencies.find { |d| d.name == "nixpkgs" }
        expect(nixpkgs).to be_a(Dependabot::Dependency)
        expect(nixpkgs.version).to eq("44a91898084f46797b5fac650c7e8c9ac38c43d4")
        expect(nixpkgs.requirements).to eq(
          [{
            requirement: nil,
            file: "flake.lock",
            source: {
              type: "tarball",
              url: "https://channels.nixos.org/nixos-unstable/nixexprs.tar.zst",
              branch: nil,
              ref: "nixos-unstable"
            },
            groups: []
          }]
        )
      end

      it "still parses indirect inputs that the registry resolved to a git host" do
        expect(dependencies.map(&:name)).to contain_exactly("nixpkgs", "home-manager")
        home_manager = dependencies.find { |d| d.name == "home-manager" }
        expect(home_manager.requirements.first[:source]).to eq(
          type: "git",
          url: "https://github.com/nix-community/home-manager",
          branch: nil,
          ref: nil
        )
      end
    end

    context "with indirect tarball inputs in other forms" do
      let(:original) { { "id" => "nixpkgs", "ref" => "nixos-25.11", "type" => "indirect" } }
      let(:locked_url) { "https://releases.nixos.org/nixos/25.11/nixos-25.11.1234.abcdef123456/nixexprs.tar.xz" }
      let(:flake_lock_content) { indirect_tarball_lock(original: original, locked_url: locked_url) }

      it "uses the channel from the ref and the suffix from the locked tarball" do
        expect(dependencies.length).to eq(1)
        expect(dependencies.first.requirements.first[:source]).to eq(
          type: "tarball",
          url: "https://channels.nixos.org/nixos-25.11/nixexprs.tar.xz",
          branch: nil,
          ref: "nixos-25.11"
        )
      end

      context "when the locked tarball is on channels.nixos.org" do
        let(:locked_url) { "https://channels.nixos.org/nixos-25.11/nixexprs.tar.gz?rev=abc" }

        it "still parses the input and keeps the suffix" do
          expect(dependencies.first.requirements.first[:source]).to include(
            url: "https://channels.nixos.org/nixos-25.11/nixexprs.tar.gz",
            ref: "nixos-25.11"
          )
        end
      end

      context "when the locked tarball is not hosted by NixOS" do
        let(:locked_url) { "https://example.com/nixos/unstable/abc/nixexprs.tar.xz" }

        it "skips the input" do
          expect(dependencies).to be_empty
        end
      end

      context "when the locked url is not a nixexprs tarball" do
        let(:locked_url) { "https://releases.nixos.org/nixos/unstable/abc/other.tar.xz" }

        it "skips the input" do
          expect(dependencies).to be_empty
        end
      end

      context "when the indirect input has no ref" do
        let(:original) { { "id" => "nixpkgs", "type" => "indirect" } }

        it "skips the input, because it does not name a channel" do
          expect(dependencies).to be_empty
        end
      end

      context "when the ref is not a channel name" do
        let(:original) { { "id" => "nixpkgs", "ref" => "pull/1489/head", "type" => "indirect" } }

        it "skips the input" do
          expect(dependencies).to be_empty
        end
      end

      context "when the input is pinned to a revision" do
        let(:original) do
          {
            "id" => "nixpkgs",
            "ref" => "nixos-25.11",
            "rev" => "0123456789abcdef0123456789abcdef01234567",
            "type" => "indirect"
          }
        end

        it "skips the input" do
          expect(dependencies).to be_empty
        end
      end
    end
  end

  def indirect_tarball_lock(original:, locked_url:)
    JSON.pretty_generate(
      "nodes" => {
        "nixpkgs_2" => {
          "locked" => {
            "lastModified" => 1_700_000_000,
            "narHash" => "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
            "rev" => "1111111111111111111111111111111111111111",
            "type" => "tarball",
            "url" => locked_url
          },
          "original" => original
        },
        "root" => { "inputs" => { "nixpkgs" => "nixpkgs_2" } }
      },
      "root" => "root",
      "version" => 7
    )
  end
end
