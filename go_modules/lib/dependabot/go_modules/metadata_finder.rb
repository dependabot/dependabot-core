# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/metadata_finders"
require "dependabot/metadata_finders/base"
require "dependabot/go_modules/path_converter"

module Dependabot
  module GoModules
    class MetadataFinder < Dependabot::MetadataFinders::Base
      extend T::Sig

      private

      sig { override.returns(T.nilable(Source)) }
      def look_up_source
        url = Dependabot::GoModules::PathConverter.git_url_for_path(dependency.name)
        Source.from_url(url) if url
      end

      # Vanity import paths are resolved through the go-import meta tag served
      # by the module's domain, so only trust sources the module path names
      sig { override.returns(T::Boolean) }
      def source_from_package_metadata?
        resolved = source
        return true unless resolved

        import_path = dependency.name.sub(%r{^golang\.org/x}, "github.com/golang")
        repo_path = "#{resolved.hostname}/#{resolved.repo}"
        azure = resolved.provider == "azure"
        !comparable_path(import_path, azure:).start_with?(comparable_path(repo_path, azure:))
      end

      # Source.from_url drops a trailing .git, and Azure repo paths include a
      # _git segment that module paths may omit
      sig { params(path: String, azure: T::Boolean).returns(String) }
      def comparable_path(path, azure:)
        host, _, rest = path.downcase.partition("/")
        rest = rest.gsub(%r{\.git(?=/|\z)}, "")
        rest = rest.sub(%r{(\A|/)_git/}, "\\1") if azure
        "#{host}/#{rest}/"
      end
    end
  end
end

Dependabot::MetadataFinders
  .register("go_modules", Dependabot::GoModules::MetadataFinder)
