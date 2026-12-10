# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/metadata_finders"
require "dependabot/metadata_finders/base"
require "dependabot/nix/channel"

module Dependabot
  module Nix
    class MetadataFinder < Dependabot::MetadataFinders::Base
      extend T::Sig

      # Channel tarballs resolve to nixpkgs revisions, so metadata points there.
      NIXPKGS_SOURCE_URL = "https://github.com/NixOS/nixpkgs"

      private

      # The source is nixpkgs or the input URL in flake.nix, unless the input
      # follows a path through another input's flake.
      sig { override.returns(T::Boolean) }
      def source_from_package_metadata?
        dependency.metadata[:follows_upstream] == true
      end

      sig { override.returns(T.nilable(Dependabot::Source)) }
      def look_up_source
        url = dependency.requirements.first&.source_string("url")

        return Source.from_url(NIXPKGS_SOURCE_URL) if Channel.channel_url?(url)

        Source.from_url(url)
      end
    end
  end
end

Dependabot::MetadataFinders.register("nix", Dependabot::Nix::MetadataFinder)
