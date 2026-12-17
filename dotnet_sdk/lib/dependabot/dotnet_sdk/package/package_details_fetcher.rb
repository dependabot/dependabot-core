# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/package/package_details"

require "dependabot/dotnet_sdk/version"

module Dependabot
  module DotnetSdk
    module Package
      class PackageDetailsFetcher
        extend T::Sig

        RELEASES_INDEX_URL = "https://builds.dotnet.microsoft.com/dotnet/release-metadata/releases-index.json"

        sig do
          params(
            dependency: Dependabot::Dependency
          ).void
        end
        def initialize(dependency:)
          @dependency = dependency
          @package_details = T.let(nil, T.nilable(Dependabot::Package::PackageDetails))
        end

        sig { returns(Dependabot::Dependency) }
        attr_reader :dependency

        sig do
          returns(T.nilable(Dependabot::Package::PackageDetails))
        end
        def fetch
          package_releases = releases.map do |release|
            package_release(
              version: release.version,
              released_at: Time.parse(release.release_date)
            )
          end

          package_details(package_releases)
        end

        private

        ObjectHash = T.type_alias { T::Hash[String, Object] }

        class SdkRelease < T::ImmutableStruct
          const :version, String
          const :release_date, String
        end
        private_constant :ObjectHash, :SdkRelease

        sig { returns(T::Array[SdkRelease]) }
        def releases
          response = releases_response
          return [] unless response.status == 200

          fields = object_hash(T.cast(JSON.parse(response.body), Object), ".NET SDK index")
          entries = array_value(fields["releases-index"], ".NET SDK index releases-index")
          entries.each_with_index.flat_map do |entry, index|
            context = ".NET SDK index releases-index[#{index}]"
            release = object_hash(entry, context)
            release_channel(string_value(release["releases.json"], "#{context}.releases.json"))
          end
        end

        sig { returns(Excon::Response) }
        def releases_response
          Dependabot::RegistryClient.get(
            url: RELEASES_INDEX_URL,
            headers: { "Accept" => "application/json" }
          )
        end

        sig { params(url: String).returns(T::Array[SdkRelease]) }
        def release_channel(url)
          response = release_channel_response(url)
          return [] unless response

          fields = object_hash(T.cast(JSON.parse(response.body), Object), ".NET SDK channel")
          array_value(
            fields.fetch("releases", []),
            ".NET SDK channel releases"
          ).each_with_index.flat_map do |release, index|
            extract_release_versions(release, ".NET SDK channel releases[#{index}]")
          end
        rescue JSON::ParserError
          raise Dependabot::DependencyFileNotResolvable, "Invalid JSON response from #{url}"
        end

        sig { params(release: Object, context: String).returns(T::Array[SdkRelease]) }
        def extract_release_versions(release, context)
          fields = object_hash(release, context)
          release_date = fields["release-date"]
          return [] unless release_date

          versions = sdk_versions(fields, context)
          return [] if versions.empty?

          date = string_value(release_date, "#{context}.release-date")
          versions.map { |version| SdkRelease.new(version: version, release_date: date) }
        end

        sig { params(fields: ObjectHash, context: String).returns(T::Array[String]) }
        def sdk_versions(fields, context)
          sdks = fields["sdks"]
          if sdks.nil?
            sdk = fields["sdk"]
            return [] if sdk.nil?

            legacy_version = object_hash(sdk, "#{context}.sdk")["version"]
            legacy_version ? [string_value(legacy_version, "#{context}.sdk.version")] : []
          else
            array_value(sdks, "#{context}.sdks").each_with_index.filter_map do |sdk, index|
              location = "#{context}.sdks[#{index}]"
              version = object_hash(sdk, location)["version"]

              string_value(version, "#{location}.version") if version
            end
          end
        end

        sig { params(value: Object, context: String).returns(ObjectHash) }
        def object_hash(value, context)
          raise TypeError, "#{context} must be an object" unless value.is_a?(Hash)

          value.to_h do |raw_key, raw_value|
            key = T.cast(raw_key, Object)
            raise TypeError, "#{context} keys must be strings" unless key.is_a?(String)

            [key, T.cast(raw_value, Object)]
          end
        end

        sig { params(value: Object, context: String).returns(T::Array[Object]) }
        def array_value(value, context)
          return [] if value == {}

          raise TypeError, "#{context} must be an array" unless value.is_a?(Array)

          value.map { |entry| T.cast(entry, Object) }
        end

        sig { params(value: Object, context: String).returns(String) }
        def string_value(value, context)
          return value if value.is_a?(String)

          raise TypeError, "#{context} must be a string"
        end

        sig { params(url: String).returns(T.nilable(Excon::Response)) }
        def release_channel_response(url)
          Dependabot::RegistryClient.get(
            url: url,
            headers: { "Accept" => "application/json" }
          )
        end

        sig do
          params(
            version: String,
            released_at: T.nilable(Time)
          ).returns(Dependabot::Package::PackageRelease)
        end
        def package_release(version:, released_at:)
          Dependabot::Package::PackageRelease.new(
            version: DotnetSdk::Version.new(version),
            released_at: released_at
          )
        end

        sig do
          params(releases: T::Array[Dependabot::Package::PackageRelease])
            .returns(Dependabot::Package::PackageDetails)
        end
        def package_details(releases)
          @package_details ||= Dependabot::Package::PackageDetails.new(
            dependency: dependency,
            releases: releases.reverse.uniq(&:version)
          )
        end
      end
    end
  end
end
