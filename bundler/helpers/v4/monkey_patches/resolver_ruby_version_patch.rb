# typed: false
# frozen_string_literal: true

require "bundler/resolver"

# The remote metadata check needs the Ruby selected by PubGrub, which can differ
# from the Ruby running Dependabot and from the first version in a Gemfile range.
module BundlerResolverRubyVersionPatch
  CONTEXT_KEY = :dependabot_bundler_ruby_resolution
  Resolution = Struct.new(:resolver, :ruby_version)

  def start
    previous_resolution = Thread.current[CONTEXT_KEY]
    Thread.current[CONTEXT_KEY] = Resolution.new(self)
    super
  ensure
    Thread.current[CONTEXT_KEY] = previous_resolution
  end

  def setup_solver
    resolution = Thread.current[CONTEXT_KEY]
    resolution.ruby_version = nil if resolution&.resolver.equal?(self)
    super
  end

  module Solver
    def solve
      super.tap do |solution|
        resolution = Thread.current[CONTEXT_KEY]
        next unless resolution&.resolver.equal?(source)

        ruby_selection = solution.find { |package, _version| package.name == "Ruby\0" }
        resolution.ruby_version = ruby_selection&.last&.version || Gem.ruby_version
      end
    end
  end

  module RemoteMetadata
    def matches_current_ruby_with_overrides?(overrides)
      resolution = Thread.current[CONTEXT_KEY]
      return super unless resolution

      # During candidate selection, PubGrub has yet to choose a Ruby version.
      ruby_version = resolution.ruby_version
      return true unless ruby_version

      ensure_required_ruby_version_loaded
      effective_required_version(@required_ruby_version, :required_ruby_version, overrides).satisfied_by?(ruby_version)
    end
  end
end

if defined?(Bundler::MatchRemoteMetadata) && Bundler::MatchRemoteMetadata.method_defined?(:incompatible_metadata_dependency)
  Bundler::Resolver.prepend(BundlerResolverRubyVersionPatch)
  Gem::PubGrub::VersionSolver.prepend(BundlerResolverRubyVersionPatch::Solver)
  Bundler::MatchRemoteMetadata.prepend(BundlerResolverRubyVersionPatch::RemoteMetadata)
end
