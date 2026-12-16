# typed: strong
# frozen_string_literal: true

require "toml-rb"
require "sorbet-runtime"

require "dependabot/dependency_file"
require "dependabot/errors"
require "dependabot/python/file_parser"
require "dependabot/python/authed_url_builder"

module Dependabot
  module Python
    class FileParser < Dependabot::FileParsers::Base
      class PipfileDocument
        extend T::Sig

        class Entry
          extend T::Sig

          sig { params(name: String, value: Object, context: String).void }
          def initialize(name:, value:, context:)
            @name = name
            @context = context
            @value = T.let(
              value.is_a?(String) ? value : PyprojectValueParser.object_hash(value, context),
              T.any(String, PyprojectValueParser::ObjectHash)
            )
          end

          sig { returns(String) }
          attr_reader :name

          sig { returns(T::Boolean) }
          def specifies_version?
            value = @value
            return true if value.is_a?(String)

            version = value["version"]
            return false if version.nil? || version == false
            return true if version.is_a?(String) || version == true

            raise TypeError, "#{@context} version must be a string or boolean"
          end

          sig { returns(T::Boolean) }
          def git_or_path?
            value = @value
            value.is_a?(Hash) && (value.key?("git") || value.key?("path"))
          end

          sig { returns(String) }
          def requirement
            value = @value
            return value.empty? ? "*" : value if value.is_a?(String)

            PyprojectValueParser.string(value["version"], "#{@context} version")
          end

          sig { returns(T.nilable(String)) }
          def lookup_version
            value = @value
            return value.strip if value.is_a?(String)

            PyprojectValueParser.optional_string(value["version"], "#{@context} version")
          end

          sig { returns(T.nilable(String)) }
          def lockfile_version
            value = @value
            version = value.is_a?(String) ? value : value["version"]
            return unless version
            return if git_or_path?

            PyprojectValueParser.string(version, "#{@context} version")
          end

          sig { returns(T.nilable(String)) }
          def index
            return if @value.is_a?(String)

            PyprojectValueParser.optional_string(@value["index"], "#{@context} index")
          end
        end

        sig { params(file: Dependabot::DependencyFile).returns(PipfileDocument) }
        def self.from_file(file)
          new(data: T.cast(TomlRB.parse(T.must(file.content)), Object), context: file.path)
        rescue TomlRB::ParseError, TomlRB::ValueOverwriteError
          raise Dependabot::DependencyFileNotParseable, file.path
        end

        sig { params(data: Object, context: String).void }
        def initialize(data:, context:)
          @data = T.let(PyprojectValueParser.object_hash(data, context), PyprojectValueParser::ObjectHash)
          @context = context
        end

        sig { params(group: String).returns(T::Array[Entry]) }
        def entries(group)
          value = @data[group]
          return [] unless value
          return [] if value.is_a?(Array) && value.empty?

          context = "#{@context} #{group}"
          PyprojectValueParser.object_hash(value, context).map do |name, requirement|
            Entry.new(name: name, value: requirement, context: "#{context} entry")
          end
        end

        sig { returns(T::Array[PyprojectValueParser::ObjectHash]) }
        def sources
          source_entries
        end

        sig { params(name: String, url: T.nilable(String)).returns(T.nilable(String)) }
        def configured_source_name(name:, url:)
          sources = source_entries
          source = sources.find do |entry|
            PyprojectValueParser.optional_string(entry["name"], "#{@context} source name") == name
          end
          return PyprojectValueParser.optional_string(source["name"], "#{@context} source name") if source

          source = sources.find { |entry| url && source_url(entry) == url }
          source ||= sources.find { |entry| url && source_urls_match?(source_url(entry), url) }
          return unless source

          PyprojectValueParser.optional_string(source["name"], "#{@context} source name")
        end

        sig { params(left: T.nilable(String), right: String).returns(T::Boolean) }
        def source_urls_match?(left, right)
          return false unless left

          normalize_source_url(left) == normalize_source_url(right)
        end

        sig { returns(T.nilable(String)) }
        def python_requirement
          value = @data["requires"]
          return if value.nil?

          requires = preparation_table(value, "requires")
          field = requires["python_full_version"] ? "python_full_version" : "python_version"
          python_requirement_value(requires[field], field)
        end

        sig { params(credentials: T::Array[Dependabot::Credential]).returns(String) }
        def with_sources(credentials)
          index_credentials = credentials.select { |entry| entry["type"] == "python_index" }
          matching_credentials = index_credentials.select { |entry| entry["index-url"] }
          used_credentials = T.let([], T::Array[Dependabot::Credential])
          sources = source_entries.filter_map do |source|
            url = source_url(source)
            next source unless url

            credential = matching_credential(matching_credentials, url)
            if credential
              used_credentials << credential
              next source.merge("url" => AuthedUrlBuilder.authed_url(credential: credential))
            end

            next source unless url.include?("${")

            nil
          end
          inserted_sources = index_credentials.reject { |entry| used_credentials.include?(entry) }
                                              .each_with_index.map do |entry, index|
            {
              "name" => "dependabot-inserted-index-#{index}",
              "url" => AuthedUrlBuilder.authed_url(credential: entry)
            }
          end

          render(@data.merge("source" => sources + inserted_sources))
        end

        sig { params(requirement: String).returns(String) }
        def with_python_requirement(requirement)
          requires = preparation_table(@data["requires"] || {}, "requires")
          if requires["python_full_version"]
            requires.delete("python_full_version")
            requires["python_version"] = requirement unless requires["python_version"]
          end
          if requires.key?("python_version")
            requires["python_version"] = python_requirement_value(requires["python_version"], "python_version")
          end
          render(@data.merge("requires" => requires))
        end

        sig { params(original: PipfileDocument).returns(String) }
        def with_source_ssl(original)
          verify_ssl = original.source_ssl?
          sources = source_entries.map { |source| source.merge("verify_ssl" => verify_ssl) }
          render(@data.merge("source" => sources))
        end

        protected

        sig { returns(T::Boolean) }
        def source_ssl?
          raise DependencyFileNotResolvable, "Unable to resolve pipfile." unless @data["source"]

          value = source_entries.first&.[]("verify_ssl")
          return true if value.nil? || value == true
          return false if value == false

          raise DependencyFileNotParseable.new(@context, "source.verify_ssl must be a boolean or nil")
        end

        private

        sig do
          params(credentials: T::Array[Dependabot::Credential], url: String).returns(T.nilable(Dependabot::Credential))
        end
        def matching_credential(credentials, url)
          credentials.find { |entry| AuthedUrlBuilder.authed_url(credential: entry) == url } ||
            credentials.find do |entry|
              source_urls_match?(T.must(entry["index-url"]).sub(/\${.*}@/, ""), url.sub(/\${.*}@/, ""))
            end
        end

        sig { params(data: PyprojectValueParser::ObjectHash).returns(String) }
        def render(data)
          T.cast(TomlRB.dump(data), String)
        end

        sig { returns(T::Array[PyprojectValueParser::ObjectHash]) }
        def source_entries
          PyprojectValueParser.array(@data.fetch("source", []), "#{@context} source")
                              .map { |value| preparation_table(value, "source entry") }
        rescue TypeError => e
          raise DependencyFileNotParseable.new(@context, e.message)
        end

        sig { params(source: PyprojectValueParser::ObjectHash).returns(T.nilable(String)) }
        def source_url(source)
          value = source["url"]
          return if value.nil?
          return value if value.is_a?(String)

          raise DependencyFileNotParseable.new(@context, "source.url must be a string or nil")
        end

        sig { params(url: String).returns(String) }
        def normalize_source_url(url)
          parts = url.split("://", 2)
          return normalize_source_url_path(url) unless parts.length == 2

          scheme = parts.fetch(0)
          remainder = parts.fetch(1)
          authority = remainder.split(%r{[/?#]}, 2).first
          return normalize_source_url_path(url) if authority.nil? || authority.empty?

          _userinfo, separator, host = authority.rpartition("@")
          normalized_authority = (separator.empty? ? authority : host).downcase
          normalized_url = "#{scheme.downcase}://#{normalized_authority}#{remainder.delete_prefix(authority)}"
          normalize_source_url_path(normalized_url)
        end

        sig { params(url: String).returns(String) }
        def normalize_source_url_path(url)
          query_index = url.index("?")
          fragment_index = url.index("#")
          suffix_index = [query_index, fragment_index].compact.min
          path = suffix_index ? T.must(url[0...suffix_index]) : url
          suffix = suffix_index ? T.must(url[suffix_index..]) : ""

          path_end = path.bytesize
          path_end -= 1 while path_end.positive? && path.getbyte(path_end - 1) == 47

          "#{T.must(path.byteslice(0, path_end))}#{suffix}"
        end

        sig { params(value: Object, field: String).returns(T.nilable(String)) }
        def python_requirement_value(value, field)
          return if value.nil?
          return value if value.is_a?(String)

          raise DependencyFileNotParseable.new(@context, "requires.#{field} must be a string or nil")
        end

        sig { params(value: Object, field: String).returns(PyprojectValueParser::ObjectHash) }
        def preparation_table(value, field)
          PyprojectValueParser.object_hash(value, "#{@context} #{field}")
        rescue TypeError => e
          raise DependencyFileNotParseable.new(@context, e.message)
        end
      end
    end
  end
end
