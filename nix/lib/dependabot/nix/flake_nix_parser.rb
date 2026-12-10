# typed: strong
# frozen_string_literal: true

require "uri"
require "sorbet-runtime"

require "dependabot/nix/channel"

module Dependabot
  module Nix
    # Parses flake.nix input URL declarations and updates their refs.
    class FlakeNixParser
      extend T::Sig

      class UrlMatch < T::ImmutableStruct
        const :url, String
        const :url_start, Integer
        const :url_end, Integer
      end
      private_constant :UrlMatch

      # Matches shorthand flake URLs: github:owner/repo/ref or github:owner/repo
      # Also handles gitlab: and sourcehut:~owner/repo/ref
      FLAKE_URL_PATTERN = %r{
        (?<scheme>github|gitlab|sourcehut):
        (?<owner>~?[a-zA-Z0-9_\-\.]+)/
        (?<repo>[a-zA-Z0-9_\-\.]+)
        (?:/(?<ref>[a-zA-Z0-9_\-\./]+))?
        (?:\?(?<query>[^"]*))?
      }x
      private_constant :FLAKE_URL_PATTERN

      # Matches indirect/registry shorthand URLs: nixpkgs/nixos-24.11
      # These have no scheme prefix (no ":") and resolve via the nix flake registry.
      INDIRECT_URL_PATTERN = %r{
        \A(?<id>[a-zA-Z0-9_\-]+)
        /(?<ref>[a-zA-Z0-9_\-\./]+)\z
      }x
      private_constant :INDIRECT_URL_PATTERN

      GENERIC_GIT_SCHEME = /\Agit(?:\+[a-zA-Z][a-zA-Z0-9+.-]*)?\z/
      private_constant :GENERIC_GIT_SCHEME

      # Matches an input URL assignment tied to a specific input name.
      # Covers the common syntactic forms:
      #   inputs.NAME.url = "URL";
      #   NAME.url = "URL";
      #   NAME = { ... url = "URL"; ... };
      #
      # We build these dynamically per input name so that the name is anchored
      # in the regex.
      sig { params(content: String, input_name: String).returns(T.nilable(InputUrl)) }
      def self.find_input_url(content, input_name)
        new(content, input_name).find
      end

      sig { params(content: String, input_name: String, new_ref: String).returns(T.nilable(String)) }
      def self.update_input_ref(content, input_name, new_ref)
        new(content, input_name).update_ref(new_ref)
      end

      sig { params(content: String, input_name: String).void }
      def initialize(content, input_name)
        @content = content
        @input_name = input_name
      end

      sig { returns(T.nilable(InputUrl)) }
      def find
        match = find_url_match
        return unless match

        url_str = match.url

        build_shorthand_input(url_str, match) ||
          build_tarball_input(url_str, match) ||
          build_git_input(
            url_str,
            { url: match.url, url_start: match.url_start, url_end: match.url_end }
          ) ||
          build_indirect_input(url_str, match)
      end

      sig { params(url_str: String, match: T::Hash[Symbol, Object]).returns(T.nilable(InputUrl)) }
      def build_git_input(url_str, match)
        uri = URI.parse(url_str)
        return unless uri.scheme&.match?(GENERIC_GIT_SCHEME)

        ref = URI.decode_www_form(uri.query || "").find { |key, _value| key == "ref" }&.last

        InputUrl.new(
          full_url: url_str,
          scheme: "git",
          owner: "",
          repo: "",
          ref: ref,
          query: uri.query,
          match_start: match_position(match[:url_start], "url_start"),
          match_end: match_position(match[:url_end], "url_end")
        )
      rescue URI::InvalidURIError
        nil
      end

      sig { params(new_ref: String).returns(T.nilable(String)) }
      def update_ref(new_ref)
        input_url = find
        return unless input_url
        return unless input_url.ref # nothing to update if no ref

        old_url = input_url.full_url
        new_url = build_updated_url(input_url, new_ref)

        updated = @content.dup
        # Replace within the known match boundaries to avoid accidental matches elsewhere
        updated[input_url.match_start...input_url.match_end] =
          T.must(updated[input_url.match_start...input_url.match_end]).sub(old_url, new_url)
        updated
      end

      private

      sig { params(value: Object, field: String).returns(Integer) }
      def match_position(value, field)
        return value if value.is_a?(Integer)

        raise TypeError, "Nix URL match #{field} must be an integer"
      end

      sig { returns(String) }
      attr_reader :content

      sig { returns(String) }
      attr_reader :input_name

      # Shorthand scheme URLs: github:, gitlab:, sourcehut:
      sig { params(url_str: String, match: UrlMatch).returns(T.nilable(InputUrl)) }
      def build_shorthand_input(url_str, match)
        url_match = FLAKE_URL_PATTERN.match(url_str)
        return unless url_match

        InputUrl.new(
          full_url: url_str,
          scheme: T.must(url_match[:scheme]),
          owner: T.must(url_match[:owner]),
          repo: T.must(url_match[:repo]),
          ref: url_match[:ref],
          query: url_match[:query],
          match_start: match.url_start,
          match_end: match.url_end
        )
      end

      # NixOS channel tarball URL, e.g. channels.nixos.org/nixos-26.05/nixexprs.tar.xz
      sig { params(url_str: String, match: UrlMatch).returns(T.nilable(InputUrl)) }
      def build_tarball_input(url_str, match)
        channel = Channel.channel_name_from_url(url_str)
        return unless channel

        InputUrl.new(
          full_url: url_str,
          scheme: "tarball",
          owner: "",
          repo: "",
          ref: channel,
          query: nil,
          match_start: match.url_start,
          match_end: match.url_end
        )
      end

      # Indirect/registry shorthand (e.g. nixpkgs/nixos-24.11)
      sig { params(url_str: String, match: UrlMatch).returns(T.nilable(InputUrl)) }
      def build_indirect_input(url_str, match)
        indirect_match = INDIRECT_URL_PATTERN.match(url_str)
        return unless indirect_match

        InputUrl.new(
          full_url: url_str,
          scheme: "indirect",
          owner: T.must(indirect_match[:id]),
          repo: "",
          ref: indirect_match[:ref],
          query: nil,
          match_start: match.url_start,
          match_end: match.url_end
        )
      end

      sig { returns(T.nilable(UrlMatch)) }
      def find_url_match
        escaped_name = Regexp.escape(input_name)
        # Nix identifiers can contain letters, digits, underscores, hyphens, and apostrophes.
        # Anchor the name so we don't match inside longer identifiers (e.g. "my-nixpkgs").
        bounded_name = "(?<![A-Za-z0-9_'\\-])#{escaped_name}(?![A-Za-z0-9_'\\-])"

        # Pattern 1: inputs.NAME.url = "URL";
        # Pattern 2: NAME.url = "URL";  (inside inputs block)
        url_assignment = /(?:inputs\.)?#{bounded_name}\.url\s*=\s*"(?<url>[^"]+)"/
        match = find_uncommented_match(url_assignment)
        return url_match(match) if match

        # Pattern 3: NAME = { ... url = "URL"; ... }
        # Use a non-greedy match to find the url inside the attribute set
        attr_set = /#{bounded_name}\s*=\s*\{[^}]*?\burl\s*=\s*"(?<url>[^"]+)"/m
        match = find_uncommented_match(attr_set)
        return url_match(match) if match

        nil
      end

      # Finds the first match that isn't inside a Nix comment (# or /* */).
      sig { params(pattern: Regexp).returns(T.nilable(MatchData)) }
      def find_uncommented_match(pattern)
        content.to_enum(:scan, pattern).each do
          match = T.must(Regexp.last_match)
          next if inside_comment?(match.begin(0))

          return match
        end
        nil
      end

      sig { params(pos: Integer).returns(T::Boolean) }
      def inside_comment?(pos)
        # Check for single-line comment: # at start of line before pos
        line_start = content.rindex("\n", pos)&.+(1) || 0
        line_before_pos = content[line_start...pos]
        return true if line_before_pos&.match?(/(?:^|[^&])#/)

        # Check for block comment: /* before pos without a closing */ between them
        last_open = content.rindex("/*", pos)
        return false unless last_open

        last_close = content.rindex("*/", pos)
        last_open > (last_close || -1)
      end

      sig { params(match: MatchData).returns(UrlMatch) }
      def url_match(match)
        UrlMatch.new(
          url: T.must(match[:url]),
          url_start: match.begin(:url),
          url_end: match.end(:url)
        )
      end

      sig { params(input_url: InputUrl, new_ref: String).returns(String) }
      def build_updated_url(input_url, new_ref)
        case input_url.scheme
        when "indirect"
          "#{input_url.owner}/#{new_ref}"
        when "tarball"
          old_channel = T.must(input_url.ref)
          input_url.full_url.sub("/#{old_channel}/", "/#{new_ref}/")
        when "git"
          update_git_ref(input_url.full_url, new_ref)
        else
          base = "#{input_url.scheme}:#{input_url.owner}/#{input_url.repo}/#{new_ref}"
          input_url.query ? "#{base}?#{input_url.query}" : base
        end
      end

      sig { params(url: String, new_ref: String).returns(String) }
      def update_git_ref(url, new_ref)
        uri = URI.parse(url)
        query = URI.decode_www_form(uri.query || "")
        query.each { |parameter| parameter[1] = new_ref if parameter.first == "ref" }
        uri.query = URI.encode_www_form(query)
        T.let(uri.to_s, String)
      end

      # Represents a parsed flake input URL from flake.nix
      class InputUrl < T::Struct
        const :full_url, String
        const :scheme, String
        const :owner, String
        const :repo, String
        const :ref, T.nilable(String)
        const :query, T.nilable(String)
        # Character positions of the URL string within the flake.nix content
        # (inside the quotes, not including the quotes themselves)
        const :match_start, Integer
        const :match_end, Integer
      end
    end
  end
end
