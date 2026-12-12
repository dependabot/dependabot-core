# typed: strict
# frozen_string_literal: true

require "excon"
require "openssl"
require "uri"

require "dependabot/metadata_finders"
require "dependabot/metadata_finders/base"
require "dependabot/registry_client"
require "dependabot/python/authed_url_builder"
require "dependabot/python/name_normaliser"

module Dependabot
  module Python
    class MetadataFinder < Dependabot::MetadataFinders::Base
      extend T::Sig

      MAIN_PYPI_URL = "https://pypi.org/pypi"
      PYPI_INTEGRITY_URL = "https://pypi.org/integrity"

      PYPI_NETWORK_ERRORS = T.let(
        [JSON::ParserError, Excon::Error::Timeout, Excon::Error::Socket,
         Excon::Error::TooManyRedirects, ArgumentError].freeze,
        T::Array[T.class_of(StandardError)]
      )

      sig do
        params(
          dependency: Dependabot::Dependency,
          credentials: T::Array[Dependabot::Credential]
        )
          .void
      end
      def initialize(dependency:, credentials:)
        super
        @pypi_listing = T.let(nil, T.nilable(T::Hash[String, T.untyped]))
        @parsed_source_urls = T.let({}, T::Hash[String, T.nilable(Dependabot::Source)])
        @pypi_version_listings = T.let({}, T::Hash[String, T.nilable(T::Hash[String, T.untyped])])
      end

      sig { returns(T.nilable(String)) }
      def homepage_url
        pypi_listing.dig("info", "home_page") ||
          pypi_listing.dig("info", "project_urls", "Homepage") ||
          pypi_listing.dig("info", "project_urls", "homepage") ||
          super
      end

      sig { override.returns(T.nilable(String)) }
      def maintainer_changes
        return unless dependency.previous_version
        return unless dependency.version

        previous_ownership = ownership_for_version(T.must(dependency.previous_version))
        current_ownership = ownership_for_version(T.must(dependency.version))

        if previous_ownership.nil? || current_ownership.nil?
          Dependabot.logger.info("Unable to determine ownership changes for #{dependency.name}")
          return
        end

        previous_org = previous_ownership["organization"]
        current_org = current_ownership["organization"]

        if previous_org != current_org && !(previous_org.nil? && current_org)
          return "The organization that maintains #{dependency.name} on PyPI has " \
                 "changed since your current version."
        end

        previous_users = ownership_users(previous_ownership)
        current_users = ownership_users(current_ownership)

        # Warn only when there were previous maintainers and none of them remain
        return unless previous_users.any? && !previous_users.intersect?(current_users)

        "None of the maintainers for your current version of #{dependency.name} are " \
          "listed as maintainers for the new version on PyPI."
      end

      sig { override.returns(T.nilable(String)) }
      def attestation_changes
        return unless dependency.previous_version
        return unless dependency.version

        if using_python_index_credentials?
          Dependabot.logger.warn(
            "Skipping provenance attestation check for #{dependency.name}: " \
            "private Python index credentials are configured"
          )
          return
        end

        previous_attested = version_attestation_status(T.must(dependency.previous_version))
        current_attested = version_attestation_status(T.must(dependency.version))

        # Only warn when both checks completed and attestation was confirmed lost.
        # A nil result means the check could not be completed (e.g. a network error).
        return unless previous_attested == true && current_attested == false

        "This version has no provenance attestation, while the previous version " \
          "(#{dependency.previous_version}) was attested. Review the " \
          "[package versions](https://pypi.org/project/#{normalised_dependency_name}/#history) " \
          "before updating."
      end

      private

      sig { override.returns(T.nilable(Dependabot::Source)) }
      def look_up_source
        source_url = exact_match_source_url_from_project_urls
        source_url ||= labelled_source_url_from_project_urls
        source_url ||= fallback_source_url
        source_url ||= source_from_description
        source_url ||= source_from_homepage

        parsed_source_from_url(source_url)
      end

      sig { returns(T.nilable(String)) }
      def exact_match_source_url_from_project_urls
        project_urls.values.find do |url|
          repo = parsed_source_from_url(url)&.repo
          repo&.downcase&.end_with?(normalised_dependency_name)
        end
      end

      sig { returns(T.nilable(String)) }
      def labelled_source_url_from_project_urls
        source_urls = source_like_project_url_labels.filter_map do |label|
          project_urls[label]
        end

        source_urls.find { |url| parsed_source_from_url(url) }
      end

      sig { returns(T.nilable(String)) }
      def fallback_source_url
        potential_source_urls = [
          pypi_listing.dig("info", "home_page"),
          pypi_listing.dig("info", "download_url"),
          pypi_listing.dig("info", "docs_url")
        ].compact

        potential_source_urls += project_urls.values

        potential_source_urls.find { |url| parsed_source_from_url(url) }
      end

      sig { returns(T::Hash[String, String]) }
      def project_urls
        pypi_listing.dig("info", "project_urls") || {}
      end

      sig { returns(T::Array[String]) }
      def source_like_project_url_labels
        ["Source", "Source Code", "Repository", "Code", "Homepage"]
      end

      # rubocop:disable Metrics/PerceivedComplexity
      sig { returns(T.nilable(String)) }
      def source_from_description
        potential_source_urls = []
        desc = pypi_listing.dig("info", "description")
        return unless desc

        desc.scan(Source::SOURCE_REGEX) do
          potential_source_urls << Regexp.last_match.to_s
        end

        # Looking for a source where the repo name exactly matches the
        # dependency name
        match_url = potential_source_urls.find do |url|
          repo = parsed_source_from_url(url)&.repo
          repo&.downcase&.end_with?(normalised_dependency_name)
        end

        return match_url if match_url

        # Failing that, look for a source where the full dependency name is
        # mentioned when the link is followed
        @source_from_description ||= T.let(
          potential_source_urls.find do |url|
            full_url = parsed_source_from_url(url)&.url
            next unless full_url

            response = Dependabot::RegistryClient.get(url: full_url)
            unless response.status == 200
              Dependabot.logger.warn("Error fetching source URL #{full_url}: HTTP #{response.status}")
              next
            end

            response.body.include?(normalised_dependency_name)
          end,
          T.nilable(String)
        )
      end
      # rubocop:enable Metrics/PerceivedComplexity

      # rubocop:disable Metrics/PerceivedComplexity
      sig { returns(T.nilable(String)) }
      def source_from_homepage
        homepage_body_local = homepage_body
        return unless homepage_body_local

        potential_source_urls = []
        homepage_body_local.scan(Source::SOURCE_REGEX) do
          potential_source_urls << Regexp.last_match.to_s
        end

        match_url = potential_source_urls.find do |url|
          repo = parsed_source_from_url(url)&.repo
          repo&.downcase&.end_with?(normalised_dependency_name)
        end

        return match_url if match_url

        @source_from_homepage ||= T.let(
          potential_source_urls.find do |url|
            full_url = parsed_source_from_url(url)&.url
            next unless full_url

            response = Dependabot::RegistryClient.get(url: full_url)
            next unless response.status == 200

            response.body.include?(normalised_dependency_name)
          end,
          T.nilable(String)
        )
      end
      # rubocop:enable Metrics/PerceivedComplexity

      sig { returns(T.nilable(String)) }
      def homepage_body
        homepage_url = pypi_listing.dig("info", "home_page")

        return unless homepage_url
        return if [
          "pypi.org",
          "pypi.python.org"
        ].include?(URI(homepage_url).host)

        @homepage_response ||= T.let(
          begin
            Dependabot::RegistryClient.get(url: homepage_url)
          rescue Excon::Error::Timeout, Excon::Error::Socket,
                 Excon::Error::TooManyRedirects, OpenSSL::SSL::SSLError, ArgumentError => e
            Dependabot.logger.warn("Error fetching Python homepage URL #{homepage_url}: #{e.class}: #{e.message}")
            nil
          end,
          T.nilable(Excon::Response)
        )

        return unless @homepage_response&.status == 200

        @homepage_response&.body
      end

      # Returns true if the version is attested, false if it is confirmed not to be
      # attested, or nil if the answer could not be determined.
      sig { params(version: String).returns(T.nilable(T::Boolean)) }
      def version_attestation_status(version)
        filenames = distribution_filenames_for_version(version)
        if filenames.nil? || filenames.empty?
          Dependabot.logger.info(
            "Unable to determine distribution files for #{dependency.name} #{version}, " \
            "skipping provenance attestation check"
          )
          return nil
        end

        # Stop at the first attested file to avoid needless requests for releases with many wheels
        unknown = T.let(false, T::Boolean)
        filenames.each do |filename|
          status = file_attestation_status(version, filename)
          return true if status

          unknown ||= status.nil?
        end

        unknown ? nil : false
      end

      # Returns true if the file has an attestation, false if PyPI confirms it has
      # none (404), or nil if the check could not be completed.
      sig { params(version: String, filename: String).returns(T.nilable(T::Boolean)) }
      def file_attestation_status(version, filename)
        url = "#{PYPI_INTEGRITY_URL}/#{normalised_dependency_name}/#{version}/#{filename}/provenance"
        response = Dependabot::RegistryClient.get(url: url)

        case response.status
        when 200
          data = JSON.parse(response.body)
          data.is_a?(Hash) && data["attestation_bundles"].is_a?(Array) && !data["attestation_bundles"].empty?
        when 404
          false
        else
          Dependabot.logger.warn("Error fetching provenance for #{filename}: HTTP #{response.status}")
          nil
        end
      rescue *PYPI_NETWORK_ERRORS => e
        Dependabot.logger.warn("Error fetching provenance for #{filename}: #{e.class}: #{e.message}")
        nil
      end

      # Prefers the sdist (a single file) and falls back to every other distribution
      # when the package does not publish one, so wheel-only packages are covered.
      sig { params(version: String).returns(T.nilable(T::Array[String])) }
      def distribution_filenames_for_version(version)
        listing = pypi_version_listing(version)
        return nil unless listing

        urls = listing["urls"]
        return nil unless urls.is_a?(Array)

        entries = urls.select { |entry| entry.is_a?(Hash) && entry["filename"].is_a?(String) }
        sdist = entries.find { |entry| entry["packagetype"] == "sdist" }
        return [sdist["filename"]] if sdist

        entries.map { |entry| entry["filename"] }
      end

      sig { params(version: String).returns(T.nilable(T::Hash[String, T.untyped])) }
      def pypi_version_listing(version)
        return @pypi_version_listings[version] if @pypi_version_listings.key?(version)

        url = "#{MAIN_PYPI_URL}/#{normalised_dependency_name}/#{version}/json"
        response = Dependabot::RegistryClient.get(url: url)
        return @pypi_version_listings[version] = JSON.parse(response.body) if response.status == 200

        Dependabot.logger.warn("Error fetching PyPI listing for #{dependency.name} #{version}: #{response.status}")
        @pypi_version_listings[version] = nil
      rescue *PYPI_NETWORK_ERRORS => e
        Dependabot.logger.warn("Error fetching PyPI listing for #{dependency.name} #{version}: #{e.class}")
        @pypi_version_listings[version] = nil
      end

      # Attestations are only checked against public PyPI. Credentials for any Python
      # index mean the package may have come from a private index, so it could be
      # compared with an unrelated public package of the same name.
      sig { returns(T::Boolean) }
      def using_python_index_credentials?
        credentials.any? { |cred| cred["type"] == "python_index" }
      end

      sig { returns(T::Hash[String, T.untyped]) }
      def pypi_listing
        return @pypi_listing unless @pypi_listing.nil?
        return @pypi_listing = {} if dependency.version&.include?("+")

        possible_listing_urls.each do |url|
          response = fetch_authed_url(url)
          next unless response.status == 200

          @pypi_listing = JSON.parse(response.body)
          return @pypi_listing
        rescue JSON::ParserError, Excon::Error::Timeout, Excon::Error::Socket, OpenSSL::SSL::SSLError => e
          Dependabot.logger.warn("Error fetching Python package listing from #{url}: #{e.class}: #{e.message}")
          next
        end

        @pypi_listing = {} # No listing found
      end

      sig { params(url: String).returns(Excon::Response) }
      def fetch_authed_url(url)
        if url.match(%r{(.*)://(.*?):(.*)@([^@]+)$}) &&
           Regexp.last_match&.captures&.[](1)&.include?("@")
          protocol, user, pass, url = T.must(Regexp.last_match).captures

          Dependabot::RegistryClient.get(
            url: "#{protocol}://#{url}",
            options: {
              user: user,
              password: pass
            }
          )
        else
          Dependabot::RegistryClient.get(url: url)
        end
      end

      sig { returns(T::Array[String]) }
      def possible_listing_urls
        index_credentials =
          credentials
          .select { |cred| cred["type"] == "python_index" }

        credential_urls = index_credentials
                          .map { |c| AuthedUrlBuilder.authed_url(credential: c) }
                          .reject { |url| url.strip.empty? }

        base_urls = if index_credentials.any?(&:replaces_base?)
                      credential_urls
                    else
                      credential_urls + [MAIN_PYPI_URL]
                    end
        base_urls = [MAIN_PYPI_URL] if base_urls.empty?

        base_urls.map do |base_url|
          # Convert /simple/ endpoints to /pypi/ for JSON API access
          json_base_url = base_url.sub(%r{/simple/?$}i, "/pypi")
          json_base_url.gsub(%r{/$}, "") + "/#{normalised_dependency_name}/json"
        end
      end

      sig { params(version: String).returns(T.nilable(T::Hash[String, T.untyped])) }
      def ownership_for_version(version)
        if version.include?("+")
          Dependabot.logger.info("Version #{version} includes a local version identifier, skipping ownership check")
          return nil
        end

        possible_version_listing_urls(version).each do |url|
          response = fetch_authed_url(url)
          unless response.status == 200
            Dependabot.logger.warn(
              "Error fetching Python package ownership from #{url} for version #{version}: " \
              "HTTP #{response.status}"
            )
            next
          end

          data = JSON.parse(response.body)
          ownership = data["ownership"]
          Dependabot.logger.debug("Found ownership for #{dependency.name} version #{version}")
          return ownership
        rescue JSON::ParserError, Excon::Error::Timeout, Excon::Error::Socket,
               Excon::Error::TooManyRedirects, OpenSSL::SSL::SSLError, ArgumentError => e
          Dependabot.logger.warn(
            "Error fetching Python package ownership from #{url} for version #{version}: #{e.class}: #{e.message}"
          )
          next
        end

        nil
      end

      sig { params(version: String).returns(T::Array[String]) }
      def possible_version_listing_urls(version)
        possible_listing_urls.map do |url|
          url.sub(%r{/json$}, "/#{URI::DEFAULT_PARSER.escape(version)}/json")
        end
      end

      sig { params(ownership: T::Hash[String, T.untyped]).returns(T::Array[String]) }
      def ownership_users(ownership)
        roles = ownership["roles"]
        return [] unless roles.is_a?(Array)

        roles.filter_map { |role| role["user"] if role.is_a?(Hash) }
      end

      # Strip [extras] from name (dependency_name[extra_dep,other_extra])
      sig { returns(String) }
      def normalised_dependency_name
        NameNormaliser.normalise(dependency.name)
      end

      sig { params(url: T.nilable(String)).returns(T.nilable(Dependabot::Source)) }
      def parsed_source_from_url(url)
        return unless url
        return @parsed_source_urls[url] if @parsed_source_urls.key?(url)

        @parsed_source_urls[url] = Source.from_url(url)
      end
    end
  end
end

Dependabot::MetadataFinders.register("pip", Dependabot::Python::MetadataFinder)
