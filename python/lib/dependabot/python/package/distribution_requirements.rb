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
          requested_version = Python::Version.new(version)
          files = fetcher.simple_distributions(response, index_url).flat_map do |release_version, distributions|
            Python::Version.new(release_version) == requested_version ? distributions : []
          end
          applicable = applicable_distributions(files, python_version)
          return if applicable.empty?

          # A constraints file may be used on multiple platforms. Require compatibility with every possible artifact.
          index = URI.parse(index_url)
          applicable.flat_map do |file|
            requirements = read(file, index: index, python_version: python_version)
            return nil unless requirements

            requirements
          end.uniq
        rescue Dependabot::SharedHelpers::HelperSubprocessFailed
          nil
        end

        sig { params(files: T::Array[Distribution], python_version: String).returns(T::Array[Distribution]) }
        private_class_method def self.applicable_distributions(files, python_version)
          python = Python::Version.new(python_version)
          eligible = files.uniq(&:url).select do |file|
            Python::Requirement.new(file.requires_python).satisfied_by?(python)
          rescue Gem::Requirement::BadRequirementError
            true
          end
          return [] if eligible.empty?

          filenames = eligible.map { |file| distribution_filename(URI.parse(file.url.to_s)) }
          indexes = T.cast(run_helper("compatible_distribution_indexes", [filenames, python_version]), T::Array[Integer])
          indexes.map { |index| eligible.fetch(index) }
        end

        sig { params(uri: URI::Generic).returns(String) }
        private_class_method def self.distribution_filename(uri)
          File.basename(T.cast(URI::DEFAULT_PARSER.unescape(uri.path.to_s), String))
        end

        sig { params(file: Distribution, index: URI::Generic, python_version: String).returns(T.nilable(T::Array[String])) }
        private_class_method def self.read(file, index:, python_version:)
          uri = URI.parse(file.url.to_s)
          return unless uri.is_a?(URI::HTTP) && uri.host

          path = uri.path.to_s
          uri.fragment = nil
          uri.userinfo = index.userinfo if index.is_a?(URI::HTTP) && uri.origin == index.origin
          filename = distribution_filename(uri)
          if file.core_metadata
            sidecar = uri.dup
            sidecar.path = "#{path}.metadata"
            requirements = download(sidecar, filename: filename, sidecar: true, python_version: python_version)
            return requirements if requirements
          end

          return unless filename.end_with?(".whl", ".tar.gz", ".zip")

          download(uri, filename: filename, sidecar: false, python_version: python_version)
        end

        sig do
          params(uri: URI::HTTP, filename: String, sidecar: T::Boolean, python_version: String)
            .returns(T.nilable(T::Array[String]))
        end
        private_class_method def self.download(uri, filename:, sidecar:, python_version:)
          Tempfile.create("dependabot-python-distribution", binmode: true) do |file|
            response = get(String(uri), response_block: download_into(file))
            next unless response.status == 200

            file.flush
            T.cast(
              run_helper("read_distribution_requirements", [file.path, filename, sidecar, python_version]),
              T.nilable(T::Array[String])
            )
          end
        rescue DownloadTooLarge, Dependabot::SharedHelpers::HelperSubprocessFailed
          nil
        end

        sig { params(function: String, args: Object).returns(Object) }
        private_class_method def self.run_helper(function, args)
          SharedHelpers.run_helper_subprocess(
            command: "pyenv exec python3 #{NativeHelpers.python_helper_path}",
            function: function,
            args: args
          )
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
