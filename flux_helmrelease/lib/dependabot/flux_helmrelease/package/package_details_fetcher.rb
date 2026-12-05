# typed: strict
# frozen_string_literal: true

require "base64"
require "time"
require "yaml"
require "sorbet-runtime"

require "dependabot/credential"
require "dependabot/dependency"
require "dependabot/errors"
require "dependabot/package/package_details"
require "dependabot/package/package_release"
require "dependabot/registry_client"
require "dependabot/flux_helmrelease/oci_registry"
require "dependabot/flux_helmrelease/pinned_charts"
require "dependabot/flux_helmrelease/registry_credentials"
require "dependabot/flux_helmrelease/version"

module Dependabot
  module FluxHelmrelease
    module Package
      # Fetches the releases of a chart from where it is sourced from: the
      # index.yaml of an HTTP HelmRepository, or the tags of an OCI registry.
      #
      # See https://helm.sh/docs/topics/chart_repository/#the-index-file and
      # https://helm.sh/docs/topics/registries/
      class PackageDetailsFetcher
        extend T::Sig

        ChartEntry = T.type_alias { T::Hash[String, Object] }

        sig do
          params(
            dependency: Dependabot::Dependency,
            credentials: T::Array[Dependabot::Credential]
          ).void
        end
        def initialize(dependency:, credentials:)
          @dependency = dependency
          @credentials = credentials
          @chart_entries = T.let(nil, T.nilable(T::Array[ChartEntry]))
          @oci_registry = T.let(nil, T.nilable(OciRegistry))
        end

        sig { returns(Dependabot::Dependency) }
        attr_reader :dependency

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig { returns(Dependabot::Package::PackageDetails) }
        def fetch
          releases = oci? ? oci_releases : index_releases

          Dependabot::Package::PackageDetails.new(dependency: dependency, releases: releases)
        end

        sig { returns(T::Boolean) }
        def oci?
          source_type == PinnedCharts::OCI_REGISTRY_SOURCE
        end

        # OCI tags don't carry a date, so release dates have to be looked up
        # (one request per version) from the manifest. Releases from an
        # index.yaml already have theirs.
        sig { params(release: Dependabot::Package::PackageRelease).returns(T.nilable(Time)) }
        def released_at(release)
          return release.released_at if release.released_at
          return unless oci?

          T.must(oci_registry).created_at(release.tag || OciRegistry.version_to_tag(release.version.to_s))
        end

        # The source code URL a chart version declares, if any.
        sig { params(version: String).returns(T.nilable(String)) }
        def source_code_url(version)
          if oci?
            annotations = T.must(oci_registry).annotations(OciRegistry.version_to_tag(version))
            return annotations[OciRegistry::SOURCE_ANNOTATION] || annotations[OciRegistry::URL_ANNOTATION]
          end

          entry = chart_entries.find { |e| e["version"].to_s == version } || chart_entries.first
          return unless entry

          (Array(entry["sources"]) + Array(entry["home"])).first&.to_s
        end

        # The index.yaml entries for this chart, one per published version.
        sig { returns(T::Array[ChartEntry]) }
        def chart_entries
          @chart_entries ||= begin
            entries = index.fetch("entries", nil)
            chart_entries = entries.is_a?(Hash) ? entries[dependency.name] : nil
            Array(chart_entries).grep(Hash)
          end
        end

        # The HelmRepository URL or OCI reference we look for releases in.
        # Charts with the same name from different sources are merged into
        # one dependency, in which case we use the first.
        sig { returns(String) }
        def source_url
          url = source_requirement&.source_string("url")
          raise "No chart source found for #{dependency.name}" unless url

          url
        end

        sig { returns(String) }
        def index_url
          "#{source_url.chomp('/')}/index.yaml"
        end

        private

        sig { returns(T.nilable(String)) }
        def source_type
          source_requirement&.source_string("type")
        end

        sig { returns(T.nilable(Dependabot::DependencyRequirement)) }
        def source_requirement
          dependency.requirements.find { |req| req.source_string("url") }
        end

        sig { returns(T::Array[Dependabot::Package::PackageRelease]) }
        def index_releases
          chart_entries.filter_map do |entry|
            version = entry["version"]&.to_s
            next unless version && FluxHelmrelease::Version.correct?(version)

            Dependabot::Package::PackageRelease.new(
              version: FluxHelmrelease::Version.new(version),
              released_at: parse_time(entry["created"]),
              url: Array(entry["urls"]).first&.to_s
            )
          end
        end

        # Newest first, which lets the LatestVersionFinder look up as few
        # release dates as possible.
        sig { returns(T::Array[Dependabot::Package::PackageRelease]) }
        def oci_releases
          releases = T.must(oci_registry).tags.filter_map do |tag|
            version = OciRegistry.tag_to_version(tag)
            next unless FluxHelmrelease::Version.correct?(version)

            Dependabot::Package::PackageRelease.new(version: FluxHelmrelease::Version.new(version), tag: tag)
          end
          releases.sort_by(&:version).reverse
        end

        sig { returns(T.nilable(OciRegistry)) }
        def oci_registry
          return unless oci?

          @oci_registry ||= OciRegistry.new(reference: source_url, credentials: credentials)
        end

        sig { returns(T::Hash[String, Object]) }
        def index
          response = Dependabot::RegistryClient.get(url: index_url, headers: auth_headers)

          raise Dependabot::PrivateSourceAuthenticationFailure, source_url if [401, 403].include?(response.status)

          unless response.status == 200
            Dependabot.logger.warn("Failed to fetch #{index_url}: HTTP #{response.status}")
            return {}
          end

          parsed = YAML.safe_load(response.body, permitted_classes: [Date, Time], aliases: true)
          parsed.is_a?(Hash) ? parsed : {}
        rescue Psych::Exception => e
          Dependabot.logger.warn("Failed to parse #{index_url}: #{e.message}")
          {}
        rescue Excon::Error::Timeout
          raise Dependabot::PrivateSourceTimedOut, source_url
        end

        # Basic auth for chart repositories that need it, configured as a
        # `helm_registry` credential whose URL prefixes the repository URL.
        sig { returns(T::Hash[String, String]) }
        def auth_headers
          credential = RegistryCredentials.for(credentials, source_url)
          return {} unless credential

          token = Base64.strict_encode64("#{credential['username']}:#{credential['password']}")
          { "Authorization" => "Basic #{token}" }
        end

        sig { params(value: T.nilable(Object)).returns(T.nilable(Time)) }
        def parse_time(value)
          case value
          when Time then value
          when Date then value.to_time
          when String then Time.parse(value)
          end
        rescue ArgumentError
          nil
        end
      end
    end
  end
end
