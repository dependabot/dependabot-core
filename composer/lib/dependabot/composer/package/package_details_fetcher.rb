# typed: strong
# frozen_string_literal: true

require "json"
require "excon"
require "nokogiri"
require "sorbet-runtime"
require "dependabot/registry_client"
require "dependabot/package/package_release"
require "dependabot/package/package_details"
require "dependabot/composer/document_value_parser"
require "dependabot/composer/manifest_document"
require "dependabot/composer/package/registry_package"

# Stores metadata for a package, including all its available versions
module Dependabot
  module Composer
    module Package
      class PackageDetailsFetcher
        extend T::Sig

        PACKAGE_TYPE = "composer"
        PACKAGE_LANGUAGE = "php"

        sig do
          params(
            dependency: Dependabot::Dependency,
            dependency_files: T::Array[Dependabot::DependencyFile],
            credentials: T::Array[Dependabot::Credential],
            ignored_versions: T::Array[String],
            security_advisories: T::Array[Dependabot::SecurityAdvisory],
            raise_on_ignored: T::Boolean
          ).void
        end
        def initialize(
          dependency:,
          dependency_files:,
          credentials:,
          ignored_versions:,
          security_advisories:,
          raise_on_ignored: false
        )
          @dependency          = dependency
          @dependency_files    = dependency_files
          @credentials         = credentials
          @ignored_versions    = ignored_versions
          @raise_on_ignored    = raise_on_ignored
          @security_advisories = security_advisories

          @registry_urls = T.let(nil, T.nilable(T::Array[String]))
          @registry_version_details = T.let(nil, T.nilable(T::Array[RegistryPackage::Release]))
        end

        sig { returns(Dependabot::Dependency) }
        attr_reader :dependency

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        attr_reader :dependency_files

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig { returns(T::Array[String]) }
        attr_reader :ignored_versions

        sig { returns(T::Array[Dependabot::SecurityAdvisory]) }
        attr_reader :security_advisories

        sig { returns(T::Array[Dependabot::Package::PackageRelease]) }
        def fetch_releases
          registry_version_details.filter_map { |release| format_version_release(release) }
        end

        sig { returns(Dependabot::Package::PackageDetails) }
        def fetch
          Dependabot::Package::PackageDetails.new(
            dependency: dependency,
            releases: fetch_releases.reverse.uniq(&:version)
          )
        end

        sig { returns(T::Array[RegistryPackage::Release]) }
        def registry_version_details
          return @registry_version_details unless @registry_version_details.nil?

          configuration = ManifestDocument.from_file(composer_file).registry_configuration

          urls = configuration.urls.map { |url| url.gsub(%r{\/$}, "") + "/packages.json" }

          urls << "https://repo.packagist.org/p2/#{dependency.name.downcase}.json" if configuration.packagist_enabled

          releases = T.let([], T::Array[RegistryPackage::Release])
          urls.each do |url|
            releases.concat(fetch_registry_versions_from_url(url))
          end

          @registry_version_details = releases.uniq(&:version_string)
        end

        sig { params(url: String).returns(T::Array[RegistryPackage::Release]) }
        def fetch_registry_versions_from_url(url)
          url_host = URI(url).host
          cred = registry_credentials.find do |c|
            registry = c["registry"]
            next unless registry

            url_host == registry || url_host == URI(registry).host
          end

          response = Dependabot::RegistryClient.get(
            url: url,
            options: {
              user: cred&.fetch("username", nil),
              password: cred&.fetch("password", nil)
            }
          )

          parse_registry_response(response, url)
        rescue Excon::Error::Socket, Excon::Error::Timeout
          []
        end

        sig { params(response: Excon::Response, url: String).returns(T::Array[RegistryPackage::Release]) }
        def parse_registry_response(response, url)
          return [] unless response.status == 200

          RegistryPackage.from_json(response.body, package_name: dependency.name, source: url).releases
        end

        sig do
          params(release_data: RegistryPackage::Release).returns(T.nilable(Dependabot::Package::PackageRelease))
        end
        def format_version_release(release_data)
          version = release_data.version_string
          return unless version && version_class.correct?(version.gsub(/^v/, ""))

          package_release(
            version: version.gsub(/^v/, ""),
            released_at: release_data.released_at,
            url: release_data.url,
            package_type: PACKAGE_TYPE
          )
        end

        sig do
          params(
            version: String,
            released_at: T.nilable(Time),
            downloads: T.nilable(Integer),
            url: T.nilable(String),
            yanked: T::Boolean,
            package_type: T.nilable(String)
          ).returns(Dependabot::Package::PackageRelease)
        end
        def package_release(version:, released_at:, downloads: nil, url: nil, yanked: false, package_type: nil)
          Dependabot::Package::PackageRelease.new(
            version: Composer::Version.new(version),
            released_at: released_at,
            yanked: yanked,
            yanked_reason: nil,
            downloads: downloads,
            url: url,
            package_type: package_type,
            language: nil
          )
        end

        sig { returns(Dependabot::DependencyFile) }
        def composer_file
          composer_file =
            dependency_files.find do |f|
              f.name == PackageManager::MANIFEST_FILENAME
            end
          raise "No #{PackageManager::MANIFEST_FILENAME}!" unless composer_file

          composer_file
        end

        sig { returns(T::Array[Dependabot::Credential]) }
        def registry_credentials
          credentials.select { |cred| cred["type"] == PackageManager::REPOSITORY_KEY } +
            auth_json_credentials
        end

        sig { returns(T::Array[Dependabot::Credential]) }
        def auth_json_credentials
          json = auth_json
          return [] unless json

          parsed_auth_json = DocumentValueParser.object_hash(
            T.cast(JSON.parse(T.must(json.content)), Object), json.path
          )
          context = "#{json.path} http-basic"
          DocumentValueParser.object_hash(parsed_auth_json.fetch("http-basic", {}), context).map do |reg, value|
            details = DocumentValueParser.object_hash(value, "#{context} entry")
            Dependabot::Credential.new(
              {
                "registry" => reg,
                "username" => DocumentValueParser.optional_string(details["username"], "#{context} username"),
                "password" => DocumentValueParser.optional_string(details["password"], "#{context} password")
              }
            )
          end
        rescue JSON::ParserError
          raise Dependabot::DependencyFileNotParseable, json.path if json

          raise Dependabot::DependencyFileNotParseable, "Unknown path"
        end

        sig { returns(T.nilable(Dependabot::DependencyFile)) }
        def auth_json
          dependency_files.find { |f| f.name == PackageManager::AUTH_FILENAME }
        end

        sig { returns(T::Array[Dependabot::Requirement]) }
        def ignore_requirements
          ignored_versions.map { |req| requirement_class.new(req.split(",")) }
        end

        sig { returns(T.class_of(Dependabot::Version)) }
        def version_class
          dependency.version_class
        end

        sig { returns(T.class_of(Dependabot::Requirement)) }
        def requirement_class
          dependency.requirement_class
        end
      end
    end
  end
end
