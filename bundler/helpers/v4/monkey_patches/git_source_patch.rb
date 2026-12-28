# typed: true
# frozen_string_literal: true

require "bundler/source"

module Bundler
  class Source
    class Git
      class GitProxy
        private

        # Bundler allows ssh authentication when talking to GitHub but there's
        # no way for Dependabot to do so (it doesn't have any ssh keys).
        # Instead, we convert all `git@github.com:` URLs to use HTTPS.
        def configured_uri
          configured_uri_for(uri)
        end

        def configured_uri_for(uri)
          uri = uri.gsub(%r{git@(.*?):/?}, 'https://\1/')
          if /https?:/.match?(uri)
            remote = ::URI.parse(uri)
            config_auth = Bundler.settings[remote.to_s] || Bundler.settings[remote.host]
            remote.userinfo ||= config_auth
            remote.to_s
          elsif File.exist?(uri)
            "file://#{uri}"
          else
            uri
          end
        end
      end
    end
  end
end

module Bundler
  class Source
    class Git < Path
      private

      # Gemspecs from git sources are evaluated without Dependabot's own gems on the load path. $LOAD_PATH is
      # process-global and Bundler evaluates git sources on worker threads, so swap it under Bundler's global lock and
      # always restore it, even when evaluating a gemspec raises.
      def serialize_gemspecs_in(destination)
        Bundler.rubygems.ext_lock.synchronize do
          original_load_paths = $LOAD_PATH.dup
          $LOAD_PATH.reject! { |p| p.include?("/gems/") }

          destination = destination.expand_path(Bundler.root) if destination.relative?
          Dir["#{destination}/#{@glob}"].each do |spec_path|
            # Evaluate gemspecs and cache the result. Gemspecs
            # in git might require git or other dependencies.
            # The gemspecs we cache should already be evaluated.
            spec = Bundler.load_gemspec(spec_path)
            next unless spec

            spec.installed_by_version = Gem::VERSION
            Bundler.rubygems.validate(spec)
            File.binwrite(spec_path, spec.to_ruby)
          end
        ensure
          $LOAD_PATH.replace(original_load_paths) if original_load_paths
        end
      end
    end
  end
end
