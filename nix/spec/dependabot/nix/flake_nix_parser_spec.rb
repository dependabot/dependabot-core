# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/nix/flake_nix_parser"

RSpec.describe Dependabot::Nix::FlakeNixParser do
  extend T::Sig

  sig { params(name: String).returns(String) }
  def flake_fixture(name)
    File.read(
      File.join(__dir__, "fixtures", name)
    )
  end

  describe ".find_input_url" do
    context "with dot-notation inputs" do
      sig { returns(String) }
      let(:content) { flake_fixture("flake.nix") }

      it "finds a URL with a ref" do
        result = T.must(described_class.find_input_url(content, "nixpkgs"))

        expect(result).not_to be_nil
        expect(result.scheme).to eq("github")
        expect(result.owner).to eq("NixOS")
        expect(result.repo).to eq("nixpkgs")
        expect(result.ref).to eq("nixos-unstable")
        expect(result.full_url).to eq("github:NixOS/nixpkgs/nixos-unstable")
      end

      it "finds a URL without a ref" do
        result = T.must(described_class.find_input_url(content, "flake-utils"))

        expect(result).not_to be_nil
        expect(result.scheme).to eq("github")
        expect(result.owner).to eq("numtide")
        expect(result.repo).to eq("flake-utils")
        expect(result.ref).to be_nil
      end

      it "returns nil for unknown input names" do
        result = described_class.find_input_url(content, "nonexistent")
        expect(result).to be_nil
      end
    end

    context "with tag-pinned inputs" do
      sig { returns(String) }
      let(:content) { flake_fixture("flake_with_tag.nix") }

      it "finds the tag ref" do
        result = T.must(described_class.find_input_url(content, "devenv"))

        expect(result).not_to be_nil
        expect(result.scheme).to eq("github")
        expect(result.owner).to eq("cachix")
        expect(result.repo).to eq("devenv")
        expect(result.ref).to eq("v0.5")
      end
    end

    context "with attribute set syntax" do
      sig { returns(String) }
      let(:content) { flake_fixture("flake_with_versioned_branch.nix") }

      it "finds URL inside attribute set block" do
        result = T.must(described_class.find_input_url(content, "home-manager"))

        expect(result).not_to be_nil
        expect(result.scheme).to eq("github")
        expect(result.owner).to eq("nix-community")
        expect(result.repo).to eq("home-manager")
        expect(result.ref).to eq("release-24.11")
      end

      it "still finds dot-notation inputs" do
        result = T.must(described_class.find_input_url(content, "nixpkgs"))

        expect(result).not_to be_nil
        expect(result.ref).to eq("nixos-24.11")
      end
    end

    context "with gitlab URL" do
      sig { returns(String) }
      let(:content) do
        <<~NIX
          {
            inputs.mylib.url = "gitlab:myorg/myrepo/main";
            outputs = { self, mylib }: { };
          }
        NIX
      end

      it "parses gitlab scheme" do
        result = T.must(described_class.find_input_url(content, "mylib"))

        expect(result).not_to be_nil
        expect(result.scheme).to eq("gitlab")
        expect(result.owner).to eq("myorg")
        expect(result.repo).to eq("myrepo")
        expect(result.ref).to eq("main")
      end
    end

    context "with sourcehut URL" do
      sig { returns(String) }
      let(:content) do
        <<~NIX
          {
            inputs.mylib.url = "sourcehut:~user/myrepo/v1.0";
            outputs = { self, mylib }: { };
          }
        NIX
      end

      it "parses sourcehut scheme with tilde prefix" do
        result = T.must(described_class.find_input_url(content, "mylib"))

        expect(result).not_to be_nil
        expect(result.scheme).to eq("sourcehut")
        expect(result.owner).to eq("~user")
        expect(result.repo).to eq("myrepo")
        expect(result.ref).to eq("v1.0")
      end
    end

    context "with query parameters" do
      sig { returns(String) }
      let(:content) do
        <<~NIX
          {
            inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable?host=github.corp.example.com";
            outputs = { self, nixpkgs }: { };
          }
        NIX
      end

      it "captures query params separately" do
        result = T.must(described_class.find_input_url(content, "nixpkgs"))

        expect(result).not_to be_nil
        expect(result.ref).to eq("nixos-unstable")
        expect(result.query).to eq("host=github.corp.example.com")
      end
    end

    context "with a generic Git URL" do
      sig { returns(String) }
      let(:content) do
        <<~NIX
          {
            inputs.mylib.url = "git+https://example.com/repo.git?ref=main&dir=nix";
            outputs = { self, mylib }: { };
          }
        NIX
      end

      it "parses the ref and query" do
        result = T.must(described_class.find_input_url(content, "mylib"))

        expect(result).not_to be_nil
        expect(result.scheme).to eq("git")
        expect(result.ref).to eq("main")
        expect(result.query).to eq("ref=main&dir=nix")
      end
    end

    context "with similar input names" do
      sig { returns(String) }
      let(:content) do
        <<~NIX
          {
            inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
            inputs.my-nixpkgs.url = "github:myorg/my-nixpkgs/main";
            outputs = { ... }: { };
          }
        NIX
      end

      it "does not match a longer name containing the input name" do
        result = T.must(described_class.find_input_url(content, "nixpkgs"))

        expect(result).not_to be_nil
        expect(result.owner).to eq("NixOS")
        expect(result.repo).to eq("nixpkgs")
      end
    end

    context "with commented-out input" do
      sig { returns(String) }
      let(:content) do
        <<~NIX
          {
            # inputs.nixpkgs.url = "github:NixOS/nixpkgs/old-ref";
            inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
            outputs = { ... }: { };
          }
        NIX
      end

      it "skips the commented line and finds the real input" do
        result = T.must(described_class.find_input_url(content, "nixpkgs"))

        expect(result).not_to be_nil
        expect(result.ref).to eq("nixos-unstable")
      end
    end

    context "with block-commented input" do
      sig { returns(String) }
      let(:content) do
        <<~NIX
          {
            /* inputs.nixpkgs.url = "github:NixOS/nixpkgs/old-ref"; */
            inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
            outputs = { ... }: { };
          }
        NIX
      end

      it "skips the block comment and finds the real input" do
        result = T.must(described_class.find_input_url(content, "nixpkgs"))

        expect(result).not_to be_nil
        expect(result.ref).to eq("nixos-unstable")
      end
    end

    context "with indirect/shorthand URL" do
      sig { returns(String) }
      let(:content) do
        <<~NIX
          {
            inputs.nixpkgs.url = "nixpkgs/nixos-24.11";
            outputs = { ... }: { };
          }
        NIX
      end

      it "parses the indirect URL" do
        result = T.must(described_class.find_input_url(content, "nixpkgs"))

        expect(result).not_to be_nil
        expect(result.scheme).to eq("indirect")
        expect(result.owner).to eq("nixpkgs")
        expect(result.ref).to eq("nixos-24.11")
      end
    end

    context "with a NixOS channel tarball URL" do
      sig { returns(String) }
      let(:content) do
        <<~NIX
          {
            inputs.nixpkgs.url = "https://channels.nixos.org/nixos-26.05/nixexprs.tar.xz";
            outputs = { self, nixpkgs }: { };
          }
        NIX
      end

      it "parses the channel name as the ref" do
        result = T.must(described_class.find_input_url(content, "nixpkgs"))

        expect(result).not_to be_nil
        expect(result.scheme).to eq("tarball")
        expect(result.ref).to eq("nixos-26.05")
        expect(result.full_url).to eq("https://channels.nixos.org/nixos-26.05/nixexprs.tar.xz")
      end
    end
  end

  describe ".update_input_ref" do
    context "with multibyte text before the input" do
      sig { returns(String) }
      let(:content) do
        <<~NIX
          {
            description = "caf\u00e9";
            inputs.nixpkgs.url = "github:NixOS/nixpkgs/old-ref";
          }
        NIX
      end

      it "uses character positions when replacing the URL" do
        updated = described_class.update_input_ref(content, "nixpkgs", "new-ref")

        expect(updated).to eq(<<~NIX)
          {
            description = "caf\u00e9";
            inputs.nixpkgs.url = "github:NixOS/nixpkgs/new-ref";
          }
        NIX
      end
    end

    context "with identical URLs on separate inputs" do
      sig { returns(String) }
      let(:content) do
        <<~NIX
          {
            inputs.first.url = "github:example/project/old-ref";
            inputs.second.url = "github:example/project/old-ref";
          }
        NIX
      end

      it "replaces only the named input's URL" do
        updated = described_class.update_input_ref(content, "second", "new-ref")

        expect(updated).to eq(<<~NIX)
          {
            inputs.first.url = "github:example/project/old-ref";
            inputs.second.url = "github:example/project/new-ref";
          }
        NIX
      end
    end

    context "with dot-notation input" do
      sig { returns(String) }
      let(:content) { flake_fixture("flake_with_tag.nix") }

      it "rewrites the ref in the URL" do
        updated = described_class.update_input_ref(content, "devenv", "v0.6.2")

        expect(updated).to include('"github:cachix/devenv/v0.6.2"')
        expect(updated).not_to include('"github:cachix/devenv/v0.5"')
      end

      it "does not modify other inputs" do
        updated = described_class.update_input_ref(content, "devenv", "v0.6.2")

        expect(updated).to include('"github:NixOS/nixpkgs/nixos-unstable"')
        expect(updated).to include('"github:numtide/flake-utils"')
      end
    end

    context "with attribute set syntax" do
      sig { returns(String) }
      let(:content) { flake_fixture("flake_with_versioned_branch.nix") }

      it "rewrites the ref inside the attribute set" do
        updated = described_class.update_input_ref(content, "home-manager", "release-25.05")

        expect(updated).to include('"github:nix-community/home-manager/release-25.05"')
        expect(updated).not_to include("release-24.11")
      end

      it "does not modify other inputs" do
        updated = described_class.update_input_ref(content, "home-manager", "release-25.05")

        expect(updated).to include('"github:NixOS/nixpkgs/nixos-24.11"')
      end
    end

    context "with query parameters" do
      sig { returns(String) }
      let(:content) do
        <<~NIX
          {
            inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-24.11?host=github.corp.example.com";
            outputs = { self, nixpkgs }: { };
          }
        NIX
      end

      it "preserves query parameters" do
        updated = described_class.update_input_ref(content, "nixpkgs", "nixos-25.05")

        expect(updated).to include('"github:NixOS/nixpkgs/nixos-25.05?host=github.corp.example.com"')
      end
    end

    context "with a generic Git URL" do
      sig { returns(String) }
      let(:content) do
        <<~NIX
          {
            inputs.mylib.url = "git+https://example.com/repo.git?ref=v1.0.0&dir=nix";
            outputs = { self, mylib }: { };
          }
        NIX
      end

      it "rewrites the ref and preserves other query parameters" do
        updated = described_class.update_input_ref(content, "mylib", "v2.0.0")

        expect(updated).to include(
          '"git+https://example.com/repo.git?ref=v2.0.0&dir=nix"'
        )
      end
    end

    context "when input has no ref" do
      sig { returns(String) }
      let(:content) { flake_fixture("flake.nix") }

      it "returns nil when there is no ref to update" do
        updated = described_class.update_input_ref(content, "flake-utils", "v2.0")
        expect(updated).to be_nil
      end
    end

    context "when input is not found" do
      sig { returns(String) }
      let(:content) { flake_fixture("flake.nix") }

      it "returns nil" do
        updated = described_class.update_input_ref(content, "nonexistent", "v1.0")
        expect(updated).to be_nil
      end
    end

    context "with indirect/shorthand URL" do
      sig { returns(String) }
      let(:content) do
        <<~NIX
          {
            inputs.nixpkgs.url = "nixpkgs/nixos-24.11";
            outputs = { ... }: { };
          }
        NIX
      end

      it "rewrites the ref in the indirect URL" do
        updated = described_class.update_input_ref(content, "nixpkgs", "nixos-25.05")

        expect(updated).to include('"nixpkgs/nixos-25.05"')
        expect(updated).not_to include("nixos-24.11")
      end
    end

    context "with a NixOS channel tarball URL" do
      sig { returns(String) }
      let(:content) do
        <<~NIX
          {
            inputs.nixpkgs.url = "https://channels.nixos.org/nixos-25.05/nixexprs.tar.xz";
            outputs = { self, nixpkgs }: { };
          }
        NIX
      end

      it "rewrites the channel segment in the URL" do
        updated = described_class.update_input_ref(content, "nixpkgs", "nixos-26.05")

        expect(updated).to include('"https://channels.nixos.org/nixos-26.05/nixexprs.tar.xz"')
        expect(updated).not_to include("nixos-25.05")
      end
    end
  end
end
