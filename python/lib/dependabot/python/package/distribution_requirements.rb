# typed: strong
# frozen_string_literal: true

require "tempfile"
require "dependabot/python/native_helpers"
require "dependabot/python/package/package_details_fetcher"

module Dependabot
  module Python
    module Package
      class DistributionRequirements
        extend T::Sig

        MAX_DOWNLOAD_BYTES = T.let(32 * 1024 * 1024, Integer)
        class DownloadTooLarge < StandardError; end

        sig do
          params(
            dependency_files: T::Array[Dependabot::DependencyFile],
            credentials: T::Array[Dependabot::Credential]
          ).void
        end
        def initialize(dependency_files:, credentials:)
          @dependency_files = dependency_files
          @credentials = credentials
        end

        sig { params(index_url: String, name: String, version: String).returns(T.nilable(T::Array[String])) }
        def fetch(index_url:, name:, version:)
          dependency = Dependabot::Dependency.new(
            name: name, version: version, package_manager: "pip", requirements: []
          )
          fetcher = PackageDetailsFetcher.new(
            dependency: dependency,
            dependency_files: @dependency_files,
            credentials: @credentials
          )
          files = fetcher.simple_distributions_for_metadata(index_url).fetch(version, [])
          sidecar = files.find(&:core_metadata)&.url
          requirements = read(sidecar, wheel: false) if sidecar
          return requirements if requirements

          wheel = files.filter_map(&:url).find { |url| URI.parse(url).path.to_s.end_with?(".whl") }
          read(wheel, wheel: true) if wheel
        rescue Excon::Error, URI::InvalidURIError, Dependabot::DependencyFileNotResolvable
          nil
        end

        private

        sig { params(url: String, wheel: T::Boolean).returns(T.nilable(T::Array[String])) }
        def read(url, wheel:)
          uri = URI.parse(url)
          return unless uri.is_a?(URI::HTTP)

          uri.fragment = nil
          uri.path = "#{uri.path}.metadata" unless wheel
          Tempfile.create("dependabot-python-distribution", binmode: true) do |file|
            response = Dependabot::RegistryClient.get(
              url: String(uri), options: { response_block: download_into(file) }, cache_errors: false
            )
            next unless response.status == 200

            file.flush
            T.cast(
              SharedHelpers.run_helper_subprocess(
                command: "pyenv exec python3 #{NativeHelpers.python_helper_path}",
                function: "read_distribution_requirements",
                args: [file.path, wheel]
              ),
              T.nilable(T::Array[String])
            )
          end
        rescue DownloadTooLarge, Excon::Error, Dependabot::SharedHelpers::HelperSubprocessFailed
          nil
        end

        sig { params(file: File).returns(T.proc.params(chunk: String, _remaining: Integer, _total: Integer).void) }
        def download_into(file)
          lambda do |chunk, _remaining, _total|
            data = T.cast(chunk, String)
            raise DownloadTooLarge if file.pos + data.bytesize > MAX_DOWNLOAD_BYTES

            file.write(data)
          end
        end
      end
    end
  end
end
