# typed: strict
# frozen_string_literal: true

require "docker_registry2"
require "json"
require "time"
require "sorbet-runtime"

require "dependabot/credential"
require "dependabot/errors"
require "dependabot/logger"
require "dependabot/flux_helmrelease/registry_credentials"

module Dependabot
  module FluxHelmrelease
    # A minimal client for charts stored as OCI artifacts, using the OCI
    # distribution API (via docker_registry2, which handles token auth).
    #
    # See https://helm.sh/docs/topics/registries/
    class OciRegistry
      extend T::Sig

      # `helm push` records these from Chart.yaml on the chart's manifest.
      CREATED_ANNOTATION = "org.opencontainers.image.created"
      SOURCE_ANNOTATION = "org.opencontainers.image.source"
      URL_ANNOTATION = "org.opencontainers.image.url"

      DOCKER_HUB_HOSTS = %w(docker.io index.docker.io).freeze
      DOCKER_HUB_REGISTRY = "registry-1.docker.io"

      OPEN_TIMEOUT_IN_SECONDS = 5
      READ_TIMEOUT_IN_SECONDS = 30

      # OCI tags can't contain "+", so Helm replaces it with "_" when pushing
      # a chart version with build metadata (e.g. 1.2.3+build -> 1.2.3_build).
      sig { params(tag: String).returns(String) }
      def self.tag_to_version(tag)
        tag.tr("_", "+")
      end

      sig { params(version: String).returns(String) }
      def self.version_to_tag(version)
        version.tr("+", "_")
      end

      # `reference` is the chart's OCI reference, e.g.
      # oci://ghcr.io/stefanprodan/charts/podinfo
      sig { params(reference: String, credentials: T::Array[Dependabot::Credential]).void }
      def initialize(reference:, credentials:)
        @reference = reference
        @credentials = credentials

        host, repository = reference.delete_prefix("oci://").chomp("/").split("/", 2)
        raise ArgumentError, "Invalid OCI reference #{reference}" unless host && repository

        @host = T.let(DOCKER_HUB_HOSTS.include?(host) ? DOCKER_HUB_REGISTRY : host, String)
        @repository = T.let(repository, String)
        @annotations = T.let({}, T::Hash[String, T::Hash[String, String]])
      end

      sig { returns(String) }
      attr_reader :reference

      sig { returns(String) }
      attr_reader :host

      sig { returns(String) }
      attr_reader :repository

      sig { returns(T::Array[String]) }
      def tags
        with_registry_errors do
          tags = client.tags(repository, auto_paginate: true).fetch("tags", nil)
          Array(tags).map(&:to_s)
        end
      rescue DockerRegistry2::NotFound
        Dependabot.logger.warn("Chart #{reference} was not found")
        []
      end

      # When the chart version was pushed, from its manifest annotations.
      sig { params(tag: String).returns(T.nilable(Time)) }
      def created_at(tag)
        created = annotations(tag)[CREATED_ANNOTATION]
        created ? Time.parse(created) : nil
      rescue ArgumentError
        nil
      end

      # The manifest annotations of a chart version, or an empty hash when
      # they can't be fetched. Annotations are only used for metadata, so
      # failures are logged rather than raised.
      sig { params(tag: String).returns(T::Hash[String, String]) }
      def annotations(tag)
        @annotations[tag] ||= begin
          manifest = with_registry_errors { client.manifest(repository, tag) }
          raw = manifest["annotations"]
          raw.is_a?(Hash) ? raw.to_h { |key, value| [key.to_s, value.to_s] } : {}
        rescue Dependabot::DependabotError, DockerRegistry2::Exception, JSON::ParserError => e
          Dependabot.logger.info("Failed to fetch the manifest of #{reference}:#{tag}: #{e.message}")
          {}
        end
      end

      private

      sig { returns(T::Array[Dependabot::Credential]) }
      attr_reader :credentials

      sig do
        type_parameters(:T)
          .params(block: T.proc.returns(T.type_parameter(:T)))
          .returns(T.type_parameter(:T))
      end
      def with_registry_errors(&block)
        yield
      rescue DockerRegistry2::RegistryAuthenticationException, DockerRegistry2::RegistryAuthorizationException
        raise Dependabot::PrivateSourceAuthenticationFailure, host
      rescue DockerRegistry2::RegistryUnknownException
        # Raised for timeouts and connection failures.
        raise Dependabot::PrivateSourceTimedOut, host
      rescue DockerRegistry2::RegistryHTTPException => e
        raise Dependabot::PrivateSourceBadResponse.new(host, e.message)
      end

      sig { returns(DockerRegistry2::Registry) }
      def client
        @client ||= T.let(
          DockerRegistry2::Registry.new(
            "https://#{host}",
            user: credential&.[]("username"),
            password: credential&.[]("password"),
            open_timeout: OPEN_TIMEOUT_IN_SECONDS,
            read_timeout: READ_TIMEOUT_IN_SECONDS,
            http_options: { proxy: ENV.fetch("HTTPS_PROXY", nil) }
          ),
          T.nilable(DockerRegistry2::Registry)
        )
      end

      sig { returns(T.nilable(Dependabot::Credential)) }
      def credential
        RegistryCredentials.for(credentials, reference)
      end
    end
  end
end
