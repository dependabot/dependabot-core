# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/credential"

module Dependabot
  module FluxHelmrelease
    # Picks the credential to use for a chart source, which may be an HTTP
    # chart repository or an OCI registry.
    module RegistryCredentials
      extend T::Sig

      # A `helm_registry` credential applies when its `url` is a prefix of the
      # source URL, ignoring the scheme so that e.g. "https://ghcr.io/org"
      # matches "oci://ghcr.io/org/charts/podinfo". For OCI registries a
      # `docker_registry` credential for the same host also applies.
      sig do
        params(credentials: T::Array[Dependabot::Credential], url: String)
          .returns(T.nilable(Dependabot::Credential))
      end
      def self.for(credentials, url)
        target = without_scheme(url)

        credentials.find do |credential|
          next false unless credential["username"] && credential["password"]

          case credential["type"]
          when "helm_registry"
            prefix = without_scheme(credential["url"].to_s)
            !prefix.empty? && (target == prefix || target.start_with?("#{prefix}/"))
          when "docker_registry"
            url.start_with?("oci://") && without_scheme(credential["registry"].to_s) == target.split("/").first
          else
            false
          end
        end
      end

      sig { params(url: String).returns(String) }
      def self.without_scheme(url)
        url.strip.sub(%r{\A[a-z][a-z0-9+.-]*://}i, "").chomp("/")
      end
    end
  end
end
