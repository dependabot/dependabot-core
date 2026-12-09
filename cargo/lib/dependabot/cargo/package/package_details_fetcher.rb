# typed: strict
# frozen_string_literal: true

require "json"
require "time"
require "excon"
require "nokogiri"
require "sorbet-runtime"
require "dependabot/registry_client"
require "dependabot/cargo"
require "dependabot/cargo/registry_response"
require "dependabot/package/package_release"
require "dependabot/package/package_details"

module Dependabot
  module Cargo
    module Package
      class PackageDetailsFetcher
        extend T::Sig

        CRATES_IO_INDEX = "sparse+https://index.crates.io/"
        PACKAGE_TYPE = "gem"
        PACKAGE_LANGUAGE = "rust"

        # fallback for empty requirement
        RUST_REQUIREMENT = "1.0"

        sig do
          params(
            dependency: Dependabot::Dependency,
            dependency_files: T::Array[Dependabot::DependencyFile],
            credentials: T::Array[Dependabot::Credential]
          ).void
        end
        def initialize(dependency:, dependency_files:, credentials:)
          @dependency = dependency
          @dependency_files = dependency_files
          @credentials = credentials

          @source_type = T.let(nil, T.nilable(String))
        end

        sig { returns(Dependabot::Dependency) }
        attr_reader :dependency

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        attr_reader :dependency_files

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig do
          returns(T.nilable(Dependabot::Package::PackageDetails))
        end
        def fetch
          releases = T.cast(crates_listing.fetch("versions", []), T::Array[T::Hash[String, T.anything]])
          package_releases = releases.reject { |v| v["yanked"] }.map do |release|
            package_release(
              version: release_version(release),
              released_at: released_at(release),
              rust_version: rust_version(release)
            )
          end

          package_details(package_releases)
        end

        private

        sig do
          returns(T::Hash[String, T.anything])
        end
        def crates_listing
          @crates_listing ||= T.let(fetch_listing(fetch_index), T.nilable(T::Hash[String, T.anything]))
        end

        sig { params(index: String).returns(T::Hash[String, T.anything]) }
        def fetch_listing(index)
          headers = default_headers
          headers.merge!(auth_headers) unless default_registry?

          url = metadata_fetch_url(dependency, index)
          Dependabot.logger.info("Calling #{url} to fetch metadata for #{dependency.name} from #{index}")

          response = RegistryClient.get(url: url, headers: headers)
          return {} if response.status == 404

          raise_for_error_status!(response, index)

          listing = RegistryResponse.with_parse_error_context(response, url) { parse_response(response, index) }
          Dependabot.logger.info("Fetched metadata for #{dependency.name} from #{index} successfully")

          listing
        end

        sig { params(response: Excon::Response, index: String).void }
        def raise_for_error_status!(response, index)
          unless default_registry?
            return RegistryResponse.raise_for_error_status!(response, index.delete_prefix("sparse+"))
          end
          return if (200..299).cover?(response.status)

          raise RegistryError.new(response.status, "crates.io index returned HTTP #{response.status}")
        end

        sig { returns(String) }
        def fetch_index
          dependency.source_string("index") || CRATES_IO_INDEX
        end

        sig { returns(T::Boolean) }
        def default_registry?
          dependency.source_string("index").nil?
        end

        sig { returns(T::Hash[String, String]) }
        def default_headers
          { "User-Agent" => "Dependabot (dependabot.com)" }
        end

        sig { returns(T::Hash[String, String]) }
        def auth_headers
          registry_name = dependency.source_string("name")
          registry_creds = credentials.find do |cred|
            cred["type"] == "cargo_registry" && cred["registry"] == registry_name
          end

          return {} unless registry_creds

          token = registry_creds["token"] || "placeholder_token"
          { "Authorization" => token }
        end

        sig { params(response: Excon::Response, index: String).returns(T::Hash[String, T.anything]) }
        def parse_response(response, index)
          if index.start_with?("sparse+")
            parsed_response = response.body.lines
                                      .map(&:strip)
                                      .reject(&:empty?)
                                      .filter_map do |line|
              JSON.parse(line)
            rescue JSON::ParserError => e
              Dependabot.logger.warn("Failed to parse line in sparse index: #{e.message}")
              nil
            end

            { "versions" => parsed_response }
          else
            JSON.parse(response.body)
          end
        end

        sig { params(dependency: Dependabot::Dependency, index: String).returns(String) }
        def metadata_fetch_url(dependency, index)
          # Determine cargo's index file path for the dependency
          index = index.delete_prefix("sparse+")
          dependency_name = dependency.name.downcase
          name_length = dependency_name.length
          dependency_path = case name_length
                            when 1, 2
                              "#{name_length}/#{dependency_name}"
                            when 3
                              "3/#{dependency_name[0]}/#{dependency_name}"
                            else
                              "#{dependency_name[0..1]}/#{dependency_name[2..3]}/#{dependency_name}"
                            end

          "#{index}#{'/' unless index.end_with?('/')}#{dependency_path}"
        end

        sig { params(release: T::Hash[String, T.anything]).returns(String) }
        def release_version(release)
          T.cast(release["num"], T.nilable(String)) || T.cast(release["vers"], String)
        end

        sig { params(release: T::Hash[String, T.anything]).returns(T.nilable(Time)) }
        def released_at(release)
          timestamp = T.cast(release["pubtime"], T.nilable(String)) ||
                      T.cast(release["created_at"], T.nilable(String))

          Time.parse(timestamp) if timestamp
        end

        sig { params(release: T::Hash[String, T.anything]).returns(T.nilable(String)) }
        def rust_version(release)
          T.cast(release["rust_version"] || release["rust"], T.nilable(String))
        end

        sig { returns(T::Boolean) }
        def wants_prerelease?
          return true if dependency.numeric_version&.prerelease?

          dependency.requirements.any? do |req|
            reqs = (req.requirement_string || "").split(",").map(&:strip)
            reqs.any? { |r| r.match?(/[A-Za-z]/) }
          end
        end

        sig { returns(T.class_of(Dependabot::Version)) }
        def version_class
          dependency.version_class
        end

        sig { returns(T.class_of(Dependabot::Requirement)) }
        def requirement_class
          dependency.requirement_class
        end

        sig do
          params(
            version: String,
            released_at: T.nilable(Time),
            rust_version: T.nilable(String),
            yanked: T::Boolean
          ).returns(Dependabot::Package::PackageRelease)
        end
        def package_release(version:, released_at:, rust_version:, yanked: false)
          Dependabot::Package::PackageRelease.new(
            version: Cargo::Version.new(version),
            released_at: released_at,
            yanked: yanked,
            yanked_reason: nil,
            package_type: PACKAGE_TYPE,
            language: Dependabot::Package::PackageLanguage.new(
              name: PACKAGE_LANGUAGE,
              version: nil,
              requirement: language_requirement(rust_version)
            )
          )
        end

        sig { params(req_string: T.nilable(String)).returns(T.nilable(Requirement)) }
        def language_requirement(req_string)
          return Requirement.new(req_string) if req_string && !req_string.empty?

          nil
        end

        sig do
          params(releases: T::Array[Dependabot::Package::PackageRelease])
            .returns(Dependabot::Package::PackageDetails)
        end
        def package_details(releases)
          @package_details ||= T.let(
            Dependabot::Package::PackageDetails.new(
              dependency: dependency,
              releases: releases.reverse.uniq(&:version)
            ),
            T.nilable(Dependabot::Package::PackageDetails)
          )
        end
      end
    end
  end
end
