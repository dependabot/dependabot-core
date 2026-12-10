# typed: strict
# frozen_string_literal: true

require "cgi"
require "json"
require "yaml"
require "sorbet-runtime"

require "dependabot/npm_and_yarn/dependency_grapher"
require "dependabot/npm_and_yarn/file_parser/json_lock"
require "dependabot/npm_and_yarn/file_parser/yarn_lock"
require "dependabot/npm_and_yarn/package_manager"

module Dependabot
  module NpmAndYarn
    class DependencyGrapher < Dependabot::DependencyGraphers::Base
      class SourceUrlResolver
        extend T::Sig

        sig { params(lockfile: Dependabot::DependencyFile, package_manager: String).void }
        def initialize(lockfile:, package_manager:)
          @lockfile = lockfile
          @package_manager = package_manager
        end

        sig { returns(T::Hash[String, String]) }
        def source_urls
          case @package_manager
          when NpmPackageManager::NAME
            npm_source_urls
          when YarnPackageManager::NAME
            yarn_source_urls
          when PNPMPackageManager::NAME
            pnpm_source_urls
          else
            {}
          end
        end

        private

        sig { returns(T::Hash[String, String]) }
        def npm_source_urls
          parsed = FileParser::JsonLock::Record.new(
            T.cast(JSON.parse(T.must(@lockfile.content)), Object),
            path: @lockfile.path,
            context: "lockfile"
          )

          packages = parsed.graph_entries("packages")
          return npm_v3_source_urls(packages) unless packages.empty?

          urls = T.let({}, T::Hash[String, String])
          collect_npm_v1_source_urls(parsed, urls)
          urls
        end

        sig do
          params(packages: T::Hash[String, T.nilable(FileParser::JsonLock::Record)])
            .returns(T::Hash[String, String])
        end
        def npm_v3_source_urls(packages)
          packages.each_with_object(T.let({}, T::Hash[String, String])) do |(path, details), urls|
            next if path.empty? || details.nil?

            entry = npm_v3_entry(path, details)
            urls[entry[0]] ||= entry[1] if entry
          end
        end

        sig { params(path: String, details: FileParser::JsonLock::Record).returns(T.nilable([String, String])) }
        def npm_v3_entry(path, details)
          version = non_empty_string(details.version)
          resolved = non_empty_string(details.resolved)
          package_name = non_empty_string(details.name || path.split("node_modules/").last)
          return unless version && resolved && package_name

          ["#{package_name}@#{version}", resolved]
        end

        sig { params(record: FileParser::JsonLock::Record, urls: T::Hash[String, String]).void }
        def collect_npm_v1_source_urls(record, urls)
          record.dependency_entries.each do |name, details|
            next if name.empty?

            version = non_empty_string(details.version)
            resolved = non_empty_string(details.resolved)
            urls["#{name}@#{version}"] ||= resolved if version && resolved

            collect_npm_v1_source_urls(details, urls)
          end
        end

        sig { returns(T::Hash[String, String]) }
        def yarn_source_urls
          parsed = FileParser::YarnLock.new(@lockfile).parsed

          parsed.each_with_object(T.let({}, T::Hash[String, String])) do |(reqs, record), urls|
            add_yarn_record_urls(reqs, record, urls)
          end
        end

        sig { params(reqs: String, record: FileParser::YarnLock::Record, urls: T::Hash[String, String]).void }
        def add_yarn_record_urls(reqs, record, urls)
          version = non_empty_string(record.version)
          url = non_empty_string(yarn_record_url(record))
          return unless version && url

          reqs.split(", ").each do |req|
            next if req == "__metadata" || req.include?("@workspace:")

            package_name = non_empty_string(yarn_package_name(req))
            urls["#{package_name}@#{version}"] ||= url if package_name
          end
        end

        sig { params(record: FileParser::YarnLock::Record).returns(T.nilable(String)) }
        def yarn_record_url(record)
          details = record.lookup_details
          archive_url = details.resolution&.[](/__archiveUrl=(.+)/, 1)
          return CGI.unescape(archive_url) if archive_url

          details.resolved
        end

        sig { params(req: String).returns(T.nilable(String)) }
        def yarn_package_name(req)
          if req.include?("@npm:")
            after_npm = req.split("@npm:", 2).last
            alias_match = after_npm&.match(/^(@?[^@]+)@/)
            return alias_match[1] if alias_match
          end

          req.split(/(?<=\w)\@/).first
        end

        sig { returns(T::Hash[String, String]) }
        def pnpm_source_urls
          parsed = YAML.safe_load_stream(T.must(@lockfile.content)).last
          return {} unless parsed.is_a?(Hash)

          packages = parsed["packages"]
          return {} unless packages.is_a?(Hash)

          packages.each_with_object(T.let({}, T::Hash[String, String])) do |(key, details), urls|
            entry = pnpm_package_entry(key.to_s, T.cast(details, Object))
            urls[entry[0]] ||= entry[1] if entry
          end
        end

        sig { params(key: String, details: Object).returns(T.nilable([String, String])) }
        def pnpm_package_entry(key, details)
          return unless details.is_a?(Hash)

          url = non_empty_string(pnpm_resolution_url(T.cast(details["resolution"], Object)))
          name_version = non_empty_string(pnpm_name_version(key, details))
          return unless url && name_version

          [name_version, url]
        end

        sig { params(resolution: Object).returns(T.nilable(String)) }
        def pnpm_resolution_url(resolution)
          return unless resolution.is_a?(Hash)

          tarball = non_empty_string(resolution["tarball"])
          return tarball if tarball
          return unless resolution["type"] == "git"

          repo = non_empty_string(resolution["repo"])
          return unless repo

          commit = non_empty_string(resolution["commit"])
          commit ? "#{repo}##{commit}" : repo
        end

        sig { params(key: String, details: T::Hash[Object, Object]).returns(T.nilable(String)) }
        def pnpm_name_version(key, details)
          name = non_empty_string(details["name"])
          version = non_empty_string(details["version"])
          return "#{name}@#{version}" if name && version

          clean = key.sub(%r{^/}, "").sub(/\(.*\)$/, "")
          at_index = clean.start_with?("@") ? clean.index("@", 1) : clean.index("@")
          return clean if at_index

          last_slash = clean.rindex("/")
          return unless last_slash

          "#{clean[0...last_slash]}@#{clean[(last_slash + 1)..]}"
        end

        sig { params(value: Object).returns(T.nilable(String)) }
        def non_empty_string(value)
          value if value.is_a?(String) && !value.empty?
        end
      end
    end
  end
end
