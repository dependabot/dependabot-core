# typed: strict
# frozen_string_literal: true

require "base64"
require "uri"

require "dependabot/dependency"
require "dependabot/errors"
require "dependabot/registry_client"
require "dependabot/source"
require "dependabot/opentofu/version"

module Dependabot
  module Opentofu
    # Opentofu::RegistryClient is a basic API client to interact with a
    # OpenTofu registry: https://api.opentofu.org/
    class RegistryClient
      extend T::Sig

      OciResponse = T.type_alias { T::Hash[String, Object] }

      require_relative "registry_client/cached_oci_token"

      private_constant :OciResponse

      # Archive extensions supported by OpenTofu for HTTP URLs
      # https://opentofu.org/docs/language/modules/sources/#http-urls
      ARCHIVE_EXTENSIONS = %w(.zip .bz2 .tar.bz2 .tar.tbz2 .tbz2 .gz .tar.gz .tgz .xz .tar.xz .txz).freeze
      PUBLIC_HOSTNAME = "registry.opentofu.org"
      API_BASE_URL = "api.opentofu.org"

      # The OpenTofu Module Registry HTTP API is wire-compatible with Terraform's,
      # so credentials issued for either ecosystem are valid here.
      ACCEPTED_CREDENTIAL_TYPES = %w(opentofu_registry terraform_registry).freeze

      sig { params(hostname: String, credentials: T::Array[Dependabot::Credential]).void }
      def initialize(hostname: PUBLIC_HOSTNAME, credentials: [])
        @hostname = hostname
        @api_base_url = T.let(API_BASE_URL, String)
        @tokens = T.let(
          credentials.each_with_object({}) do |item, memo|
            # Only Bearer-token shaped creds belong here; OCI-only entries
            # (username/password) would otherwise store a nil token and
            # trigger a malformed `Authorization: Bearer ` header.
            next unless ACCEPTED_CREDENTIAL_TYPES.include?(item["type"]) && item["token"]

            memo[item["host"]] = item["token"]
          end,
          T::Hash[String, String]
        )
      end

      # rubocop:disable Metrics/PerceivedComplexity
      # rubocop:disable Metrics/AbcSize
      # rubocop:disable Metrics/CyclomaticComplexity
      # See https://opentofu.org/docs/language/modules/sources/#http-urls for
      # details of how OpenTofu handle HTTP(S) sources for modules
      sig { params(raw_source: String).returns(String) }
      def self.get_proxied_source(raw_source)
        return raw_source unless raw_source.start_with?("http")

        uri = URI.parse(T.must(raw_source.split(%r{(?<!:)//}).first))
        return raw_source if ARCHIVE_EXTENSIONS.any? { |ext| uri.path&.end_with?(ext) }
        return raw_source if URI.parse(raw_source).query&.include?("archive=")

        url = T.must(raw_source.split(%r{(?<!:)//}).first) + "?opentofu-get=1"
        host = URI.parse(raw_source).host

        response = Dependabot::RegistryClient.get(url: url)
        raise PrivateSourceAuthenticationFailure, host if response.status == 401

        return T.must(response.headers["X-OpenTofu-Get"]) if response.headers["X-OpenTofu-Get"]

        doc = Nokogiri::XML(response.body)
        doc.css("meta").find do |tag|
          tag.attributes&.fetch("name", nil)&.value == "opentofu-get"
        end&.attributes&.fetch("content", nil)&.value
      rescue Excon::Error::Socket, Excon::Error::Timeout => e
        raise PrivateSourceAuthenticationFailure, host if e.message.include?("no address for")

        raw_source
      end
      # rubocop:enable Metrics/CyclomaticComplexity
      # rubocop:enable Metrics/AbcSize
      # rubocop:enable Metrics/PerceivedComplexity

      # Fetch all tags for an OCI module artifact via the Distribution v2
      # `GET /v2/<repo>/tags/list` endpoint. Returns Version objects whose
      # to_s preserves the original tag string (so `v1.0.0` round-trips).
      #
      # @param artifact_identifier [String] "<host[:port]>/<repo>"
      # @param credentials [Array<Dependabot::Credential>]
      # @return [Array<Dependabot::Opentofu::Version>]
      sig do
        params(
          artifact_identifier: String,
          credentials: T::Array[Dependabot::Credential]
        ).returns(T::Array[Dependabot::Opentofu::Version])
      end
      def self.all_oci_tags(artifact_identifier:, credentials: [])
        host, _, repo = artifact_identifier.partition("/")
        if host.empty? || repo.empty?
          raise Dependabot::DependabotError, "Invalid OCI artifact: '#{artifact_identifier}'"
        end

        scheme = oci_scheme_for(host)
        next_url = T.let("#{scheme}://#{host}/v2/#{repo}/tags/list", T.nilable(String))
        tags = T.let([], T::Array[String])

        while next_url
          response = oci_get(next_url, host: host, credentials: credentials)
          case response.status
          when 200
            body = JSON.parse(response.body)
            tags.concat(Array(body["tags"]))
          when 401, 403
            raise Dependabot::PrivateSourceAuthenticationFailure, host
          when 404
            raise Dependabot::DependabotError,
                  "OCI repository '#{repo}' not found on registry '#{host}'"
          else
            raise Dependabot::DependabotError,
                  "OCI registry '#{host}' returned HTTP #{response.status} listing tags for '#{repo}'"
          end
          next_url = oci_next_page_url(response.headers["Link"], base: "#{scheme}://#{host}")
        end

        tags.filter_map { |t| Version.new(t) if Version.correct?(t) }
      rescue Excon::Error::Socket, Excon::Error::Timeout
        raise Dependabot::PrivateSourceBadResponse, host
      end

      # Fetch the package hashes for every platform of a given provider version.
      # Returns a Hash mapping "<os>_<arch>" strings to arrays of hash strings
      # (e.g. {"linux_amd64" => ["h1:...", "zh:..."], "darwin_arm64" => [...]}).
      # Returns nil when the registry does not include the `packages` field
      # (e.g. the Terraform registry).
      sig do
        params(identifier: String, version: String)
          .returns(T.nilable(T::Hash[String, T::Array[String]]))
      end
      def all_provider_package_hashes(identifier:, version:)
        base_url = service_url_for_registry("providers.v1")
        response = http_get!(URI.join(base_url, "#{identifier}/#{version}/download/linux/amd64"))
        body = JSON.parse(response.body)

        packages = body["packages"]
        return nil unless packages.is_a?(Hash)

        packages.each_with_object({}) do |(platform, info), result|
          next unless info.is_a?(Hash)

          hashes = Array(info["hashes"])
          if hashes.empty?
            Dependabot.logger.debug(
              "No package hashes for #{identifier} v#{version} on platform #{platform}; " \
              "registry returned hashes=#{info['hashes'].inspect}"
            )
          end
          result[platform] = hashes
        end
      rescue Excon::Error, JSON::ParserError
        raise error("Could not fetch provider package hashes for #{identifier} v#{version}")
      end

      # Fetch all the versions of a provider, and return a Version
      # representation of them.
      #
      # @param identifier [String] the identifier for the dependency, i.e:
      # "hashicorp/aws"
      # @return [Array<Dependabot::Opentofu::Version>]
      # @raise [Dependabot::DependabotError] when the versions cannot be retrieved
      sig { params(identifier: String).returns(T::Array[Dependabot::Opentofu::Version]) }
      def all_provider_versions(identifier:)
        base_url = service_url_for_registry("providers.v1")
        response = http_get!(URI.join(base_url, "#{identifier}/versions"))

        JSON.parse(response.body)
            .fetch("versions")
            .map { |release| version_class.new(release.fetch("version")) }
      rescue Excon::Error
        raise error("Could not fetch provider versions")
      end

      # Fetch all the versions of a module, and return a Version
      # representation of them.
      #
      # @param identifier [String] the identifier for the dependency, i.e:
      # "hashicorp/consul/aws"
      # @return [Array<Dependabot::Opentofu::Version>]
      # @raise [Dependabot::DependabotError] when the versions cannot be retrieved
      sig { params(identifier: String).returns(T::Array[Dependabot::Opentofu::Version]) }
      def all_module_versions(identifier:)
        base_url = service_url_for_registry("modules.v1")
        response = http_get!(URI.join(base_url, "#{identifier}/versions"))

        JSON.parse(response.body)
            .fetch("modules").first.fetch("versions")
            .map { |release| version_class.new(release.fetch("version")) }
      end

      # Fetch the "source" for a module or provider. We use the API to fetch
      # the source for a dependency, this typically points to a source code
      # repository, and then instantiate a Dependabot::Source object that we
      # can use to fetch Metadata about a specific version of the dependency.
      #
      # @param dependency [Dependabot::Dependency] the dependency who's source
      # we're attempting to find
      # @return [nil, Dependabot::Source]
      sig { params(dependency: Dependabot::Dependency).returns(T.nilable(Dependabot::Source)) }
      def source(dependency:)
        type = T.must(dependency.source_string("type"))
        base_url = url_for_api("/registry/docs/")
        case type
        when "module", "modules", "registry"
          download_url = URI.join(base_url, "modules/#{dependency.name}/#{dependency.version}/download")
          response = http_get(download_url)
          return nil unless response.status == 204

          source_url = response.headers.fetch("X-OpenTofu-Get")
          source_url = URI.join(download_url, source_url).to_s if
            source_url.start_with?("/", "./", "../")
          source_url = RegistryClient.get_proxied_source(source_url) if source_url
        when "provider", "providers"
          url = URI.join(base_url, "providers/#{dependency.name}/v#{dependency.version}/index.json")
          response = http_get(url)
          return nil unless response.status == 200

          source_url = JSON.parse(response.body).dig("docs", "index", "edit_link")
        end

        Source.from_url(source_url) if source_url
      rescue JSON::ParserError, Excon::Error::Timeout
        nil
      end

      # Perform service discovery and return the absolute URL for
      # the requested service.
      #
      # @param service_key [String] the service type
      # @param return String
      # @raise [Dependabot::PrivateSourceAuthenticationFailure] when the service is not available
      sig { params(service_key: String).returns(String) }
      def service_url_for_registry(service_key)
        url_for_registry(services.fetch(service_key))
      rescue KeyError
        available = services.keys.empty? ? "none" : services.keys.join(", ")
        raise DependabotError,
              "Registry at #{hostname} does not support required service '#{service_key}'. " \
              "Available services: #{available}"
      end

      # localhost registries are commonly served over plain HTTP in dev.
      sig { params(host: String).returns(String) }
      def self.oci_scheme_for(host)
        bare_host = host.split(":").first
        %w(localhost 127.0.0.1).include?(bare_host) ? "http" : "https"
      end
      private_class_method :oci_scheme_for

      sig do
        params(
          url: String,
          host: String,
          credentials: T::Array[Dependabot::Credential]
        ).returns(Excon::Response)
      end
      def self.oci_get(url, host:, credentials:)
        cred = credentials.reverse_each.find do |c|
          ACCEPTED_CREDENTIAL_TYPES.include?(c["type"]) && (c["host"] == host || c["registry"] == host)
        end

        headers = {}
        headers["Authorization"] = oci_auth_header(cred) if cred

        response = Dependabot::RegistryClient.get(url: url, headers: headers)

        # OCI Distribution Spec: on 401 without explicit credentials, attempt the
        # WWW-Authenticate Bearer challenge to access public registries anonymously.
        if response.status == 401 && cred.nil?
          token = oci_anonymous_bearer_token(response.headers["WWW-Authenticate"])
          if token
            response = Dependabot::RegistryClient.get(
              url: url,
              headers: { "Authorization" => "Bearer #{token}" }
            )
          end
        end

        response
      end
      private_class_method :oci_get

      sig { params(www_authenticate: T.nilable(String)).returns(T.nilable(String)) }
      def self.oci_anonymous_bearer_token(www_authenticate)
        token_url = oci_bearer_token_url(www_authenticate)
        return nil unless token_url

        cached = oci_token_cache[token_url]
        return cached.token if cached && cached.expires_at > Time.now.to_f

        token_response = Dependabot::RegistryClient.get(url: token_url, headers: {})
        return nil unless token_response.status == 200

        fields = oci_response_object(token_response.body, "OCI token response")
        entry = CachedOciToken.from_fields(fields)
        return nil unless entry

        oci_token_cache[token_url] = entry
        entry.token
      rescue StandardError
        nil
      end
      private_class_method :oci_anonymous_bearer_token

      sig { params(body: String, context: String).returns(OciResponse) }
      def self.oci_response_object(body, context)
        value = T.cast(JSON.parse(body), Object)
        raise TypeError, "#{context} must be an object" unless value.is_a?(Hash)

        value.to_h do |raw_key, raw_value|
          key = T.cast(raw_key, Object)
          raise TypeError, "#{context} keys must be strings" unless key.is_a?(String)

          [key, T.cast(raw_value, Object)]
        end
      end
      private_class_method :oci_response_object

      # Parses a `WWW-Authenticate: Bearer realm="...",service="...",scope="..."`
      # challenge and returns the token endpoint URL, or nil if not a Bearer challenge.
      sig { params(www_authenticate: T.nilable(String)).returns(T.nilable(String)) }
      def self.oci_bearer_token_url(www_authenticate)
        return nil unless www_authenticate&.start_with?("Bearer ")

        realm   = www_authenticate[/realm="([^"]+)"/, 1]
        service = www_authenticate[/service="([^"]+)"/, 1]
        scope   = www_authenticate[/scope="([^"]+)"/, 1]
        return nil unless realm

        params = {}
        params["service"] = service if service
        params["scope"]   = scope   if scope
        "#{realm}?#{URI.encode_www_form(params)}"
      end
      private_class_method :oci_bearer_token_url

      sig { returns(T::Hash[String, CachedOciToken]) }
      def self.oci_token_cache
        @oci_token_cache ||= T.let({}, T.nilable(T::Hash[String, CachedOciToken]))
      end
      private_class_method :oci_token_cache

      # Basic for username/password pairs (OCI Distribution v2), Bearer for
      # token-only creds (existing OpenTofu HTTP registry behaviour).
      sig { params(cred: Dependabot::Credential).returns(String) }
      def self.oci_auth_header(cred)
        if cred["username"] && cred["password"]
          "Basic " + Base64.strict_encode64("#{cred['username']}:#{cred['password']}")
        else
          "Bearer #{cred['token']}"
        end
      end
      private_class_method :oci_auth_header

      # Parses RFC 5988 `Link: <…>; rel="next"` from /tags/list responses.
      sig { params(link_header: T.nilable(String), base: String).returns(T.nilable(String)) }
      def self.oci_next_page_url(link_header, base:)
        return nil if link_header.nil? || link_header.empty?

        link_header.split(",").each do |part|
          match = part.strip.match(/\A<([^>]+)>\s*;\s*rel="?next"?\z/)
          next unless match

          target = T.must(match[1])
          return target.start_with?("http") ? target : "#{base}#{target}"
        end
        nil
      end
      private_class_method :oci_next_page_url

      private

      sig { returns(String) }
      attr_reader :hostname, :api_base_url

      sig { returns(T::Hash[String, String]) }
      attr_reader :tokens

      sig { returns(T.class_of(Dependabot::Opentofu::Version)) }
      def version_class
        Version
      end

      sig { params(hostname: String).returns(T::Hash[String, String]) }
      def headers_for(hostname)
        token = tokens[hostname]
        token ? { "Authorization" => "Bearer #{token}" } : {}
      end

      sig { returns(T::Hash[String, String]) }
      def services
        @services ||= T.let(
          begin
            response = http_get(url_for_registry("/.well-known/terraform.json"))
            case response.status
            when 200
              JSON.parse(response.body)
            when 500..599
              # Server error - likely a temporary outage
              raise RegistryError.new(
                response.status,
                "Registry at #{hostname} is currently unavailable (HTTP #{response.status})." \
                "This may be a temporary outage - please try again later."
              )
            when 401
              # Authentication required or failed
              raise PrivateSourceAuthenticationFailure, hostname
            when 404
              # Service discovery not supported
              raise RegistryError.new(
                response.status,
                "Registry at #{hostname} does not support service discovery: (/.well-known/terraform.json not found)"
              )
            else
              # Unexpected status code
              raise RegistryError.new(
                response.status,
                "Registry at #{hostname} returned unexpected status #{response.status} for service discovery endpoint"
              )
            end
          end,
          T.nilable(T::Hash[String, String])
        )
      end

      sig { params(type: String).returns(String) }
      def service_key_for(type)
        case type
        when "module", "modules", "registry"
          "modules.v1"
        when "provider", "providers"
          "providers.v1"
        else
          raise error("Invalid source type")
        end
      end

      sig { params(url: T.any(String, URI::Generic)).returns(Excon::Response) }
      def http_get(url)
        Dependabot::RegistryClient.get(
          url: url.to_s,
          headers: headers_for(hostname)
        )
      rescue Excon::Error::Socket, Excon::Error::Timeout
        raise PrivateSourceBadResponse, hostname
      end

      sig { params(url: URI::Generic).returns(Excon::Response) }
      def http_get!(url)
        response = http_get(url)

        raise Dependabot::PrivateSourceAuthenticationFailure, hostname if response.status == 401
        raise error("Response from registry was #{response.status}") unless response.status == 200

        response
      end

      sig { params(path: String).returns(String) }
      def url_for_registry(path)
        uri = URI.parse(path)
        return uri.to_s if uri.scheme == "https"
        raise error("Unsupported scheme provided") if uri.host && uri.scheme

        uri.host = hostname
        uri.scheme = "https"
        uri.to_s
      end

      sig { params(path: String).returns(String) }
      def url_for_api(path)
        uri = URI.parse(path)
        return uri.to_s if uri.scheme == "https"
        raise error("Unsupported scheme provided") if uri.host && uri.scheme

        uri.host = api_base_url
        uri.scheme = "https"
        uri.to_s
      end

      sig { params(message: String).returns(Dependabot::DependabotError) }
      def error(message)
        Dependabot::DependabotError.new(message)
      end
    end
  end
end
