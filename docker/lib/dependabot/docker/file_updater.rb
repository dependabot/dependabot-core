# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/file_fetchers"
require "dependabot/file_fetchers/base"
require "dependabot/docker/file_parser"
require "dependabot/docker/global_arg_expansion"
require "dependabot/shared/shared_file_updater"

module Dependabot
  module Docker
    class FileUpdater < Dependabot::Shared::SharedFileUpdater
      extend T::Sig

      YAML_REGEXP = /^[^\.].*\.ya?ml$/i
      FROM_REGEX = /FROM(\s+--platform\=\S+)?/i

      sig { override.returns(String) }
      def file_type
        "Dockerfile or Containerfile"
      end

      sig { override.returns(Regexp) }
      def yaml_file_pattern
        YAML_REGEXP
      end

      sig { override.returns(Regexp) }
      def container_image_regex
        %r{^#{FROM_REGEX}\s+(docker\.io/)?}o
      end

      private

      sig { override.params(file: Dependabot::DependencyFile, content: String).returns(String) }
      def updated_image_declarations(file, content)
        expansion = GlobalArgExpansion.new(content, image_spec: FileParser::IMAGE_SPEC)
        expansion.write_back(super(file, expansion.content))
      end
    end
  end
end

Dependabot::FileUpdaters.register("docker", Dependabot::Docker::FileUpdater)
