# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/error_report_context"
require "dependabot/shared_helpers"

# This class provides a thin wrapper around our normal usage of Excon as a simple HTTP client in order to
# provide some minor caching functionality.
#
# This is not used to support full response caching currently, we just use it to ensure we detect unreachable
# hosts and fast-fail on any subsequent requests to them to avoid excessive use of retries and connect- or
# read-timeouts as some jobs tend to be sensitive to exceeding our overall 45 minute timeout.
module Dependabot
  class RegistryClient
    extend T::Sig

    CachedErrorType = T.type_alias { T.any(Excon::Error::Timeout, Excon::Error::Socket) }

    @cached_errors = T.let({}, T::Hash[T.nilable(String), CachedErrorType])

    sig do
      params(
        url: String,
        headers: T::Hash[T.any(String, Symbol), T.anything],
        options: T::Hash[Symbol, T.anything],
        cache_errors: T::Boolean
      )
        .returns(Excon::Response)
    end
    def self.get(url:, headers: {}, options: {}, cache_errors: true)
      raise T.must(cached_error_for(url)) if cache_errors && cached_error_for(url)

      Excon.get(
        url,
        idempotent: true,
        **SharedHelpers.excon_defaults({ headers: headers }.merge(options)),
        retry_interval: 5
      )
    rescue Excon::Error::Timeout, Excon::Error::Socket => e
      handle_request_error(e, http_method: "GET", url: url, cache_errors: cache_errors)
    end

    sig do
      params(
        url: String,
        headers: T::Hash[T.any(String, Symbol), T.anything],
        options: T::Hash[Symbol, T.anything]
      )
        .returns(Excon::Response)
    end
    def self.head(url:, headers: {}, options: {})
      raise T.must(cached_error_for(url)) if cached_error_for(url)

      Excon.head(
        url,
        idempotent: true,
        **SharedHelpers.excon_defaults({ headers: headers }.merge(options))
      )
    rescue Excon::Error::Timeout, Excon::Error::Socket => e
      handle_request_error(e, http_method: "HEAD", url: url)
    end

    sig { void }
    def self.clear_cache!
      @cached_errors = {}
    end

    sig do
      params(error: CachedErrorType, http_method: String, url: String, cache_errors: T::Boolean)
        .returns(T.noreturn)
    end
    private_class_method def self.handle_request_error(error, http_method:, url:, cache_errors: true)
      # Replayed cached errors keep the context of the request that originally failed
      raise error if cache_errors && cached_error_for(url).equal?(error)

      cache_error(url, error) if cache_errors && cacheable_error?(error)
      ErrorReportContext.attach(error, { http_method: http_method, host: ErrorReportContext.host_for(url) })
      raise error
    end

    sig { params(url: String, error: CachedErrorType).void }
    private_class_method def self.cache_error(url, error)
      host = URI(url).host
      @cached_errors[host] = error
    end

    sig { params(url: String).returns(T.nilable(CachedErrorType)) }
    private_class_method def self.cached_error_for(url)
      host = URI(url).host
      @cached_errors.fetch(host, nil)
    end

    sig { params(error: CachedErrorType).returns(T::Boolean) }
    private_class_method def self.cacheable_error?(error)
      if error.is_a?(Excon::Error::Socket)
        case error.socket_error
        when EOFError
          return false
        end
      end

      true
    end
  end
end
