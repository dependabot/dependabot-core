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

        sig { params(url: String, options: SharedHelpers::ExconOptions).returns(Excon::Response) }
        def self.get(url, options = {})
          defaults = SharedHelpers.excon_defaults(options)
          Excon.get(url, **defaults, retry_limit: 0, read_timeout: 5, redirect_limit: 2, expects: 200..499)
        end

        sig do
          params(index_url: String, name: String, version: String, python_version: String)
            .returns(T.nilable(T::Array[String]))
        end
        def self.fetch(index_url:, name:, version:, python_version:)
          dependency = Dependabot::Dependency.new(
            name: name, version: version, package_manager: "pip", requirements: []
          )
          response = get(
            "#{index_url}#{NameNormaliser.normalise(name)}/",
            headers: { "Accept" => PackageDetailsFetcher::SIMPLE_API_ACCEPT }
          )
          return unless response.status == 200

          fetcher = PackageDetailsFetcher.new(dependency: dependency, dependency_files: [], credentials: [])
          files = fetcher.simple_distributions(response, index_url).fetch(version, [])
          python = Python::Version.new(python_version)
          applicable = files.select { |file| supports_python?(file, python) }.uniq(&:url)
          return if applicable.empty?

          # A constraints file may be used on multiple platforms. Require compatibility with every possible artifact.
          applicable.flat_map do |file|
            requirements = read(file, index: URI.parse(index_url))
            return nil unless requirements

            requirements
          end.uniq
        end

        sig { params(file: Distribution, python: Python::Version).returns(T::Boolean) }
        private_class_method def self.supports_python?(file, python)
          return false unless Python::Requirement.new(file.requires_python).satisfied_by?(python)

          filename = File.basename(URI.parse(file.url.to_s).path.to_s)
          return true unless filename.end_with?(".whl")

          tags, abi, = filename.delete_suffix(".whl").split("-").last(3)
          return true unless tags && abi&.match?(/\Acp\d/)

          tag = "cp#{python.release_segment.first(2).join}"
          tags.split(".").any? { |value| !value.match?(/\Acp\d+\z/) || value == tag }
        rescue Gem::Requirement::BadRequirementError
          true
        end

        sig { params(file: Distribution, index: URI::Generic).returns(T.nilable(T::Array[String])) }
        private_class_method def self.read(file, index:)
          uri = URI.parse(file.url.to_s)
          return unless uri.is_a?(URI::HTTP) && uri.host

          path = uri.path.to_s
          uri.fragment = nil
          if index.is_a?(URI::HTTP) && uri.origin == index.origin &&
             path.start_with?(index.path.to_s.sub(%r{/simple/?\z}i, "/"))
            uri.userinfo = index.userinfo
          end
          if file.core_metadata
            sidecar = uri.dup
            sidecar.path = "#{path}.metadata"
            requirements = download(sidecar, wheel: false)
            return requirements if requirements
          end

          download(uri, wheel: true) if path.end_with?(".whl")
        end

        sig { params(uri: URI::HTTP, wheel: T::Boolean).returns(T.nilable(T::Array[String])) }
        private_class_method def self.download(uri, wheel:)
          Tempfile.create("dependabot-python-distribution", binmode: true) do |file|
            response = get(String(uri), response_block: download_into(file))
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
        rescue DownloadTooLarge, Dependabot::SharedHelpers::HelperSubprocessFailed
          nil
        end

        sig { params(file: File).returns(T.proc.params(chunk: String, _remaining: Integer, _total: Integer).void) }
        private_class_method def self.download_into(file)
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
