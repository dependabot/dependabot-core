# typed: strict
# frozen_string_literal: true

require "cgi"
require "dependabot/shared_helpers"
require "dependabot/errors"
require "dependabot/npm_and_yarn/file_parser"
require "dependabot/npm_and_yarn/native_helpers"
require "dependabot/package/npm_lockfile_details"
require "sorbet-runtime"

module Dependabot
  module NpmAndYarn
    class FileParser < Dependabot::FileParsers::Base
      class YarnLock
        extend T::Sig

        require_relative "yarn_lock/record"

        sig { params(dependency_file: Dependabot::DependencyFile, dealias_packages: T::Boolean).void }
        def initialize(dependency_file, dealias_packages: false)
          @dependency_file = dependency_file
          @dealias_packages = dealias_packages
          @parsed = T.let(nil, T.nilable(T::Hash[String, Record]))
        end

        sig { returns(T::Hash[String, Record]) }
        def parsed
          return @parsed if @parsed

          result = SharedHelpers.in_a_temporary_directory do
            File.write("yarn.lock", @dependency_file.content)

            SharedHelpers.run_helper_subprocess(
              command: NativeHelpers.helper_path,
              function: "yarn:parseLockfile",
              args: [Dir.pwd]
            )
          rescue SharedHelpers::HelperSubprocessFailed => e
            raise Dependabot::OutOfDisk, e.message if e.message.end_with?("No space left on device")
            raise Dependabot::OutOfDisk, e.message if e.message.end_with?("Out of diskspace")
            raise Dependabot::OutOfMemory, e.message if e.message.end_with?("MemoryError")

            raise Dependabot::DependencyFileNotParseable, @dependency_file.path
          end

          @parsed = parse_records(result)
        end

        sig { returns(Dependabot::FileParsers::Base::DependencySet) }
        def dependencies
          dependency_set = Dependabot::FileParsers::Base::DependencySet.new

          parsed.each do |reqs, details|
            reqs.split(", ").each do |req|
              next if workspace_package?(req)
              next if req == "__metadata"

              version = Version.semver_for(details.version)
              next unless version

              if alias_package?(req)
                # Skip unless we are dealiasing packages
                next unless dealias_packages?

                real_name = extract_real_name_from_yarn_alias(req)
                next unless real_name

                alias_name = T.must(req.split(/(?<=\w)\@npm:/).first)

                dependency_set << Dependency.new(
                  name: real_name,
                  version: version.to_s,
                  package_manager: "npm_and_yarn",
                  requirements: [],
                  metadata: { alias: alias_name }
                )
              else
                dependency_set << Dependency.new(
                  name: T.must(req.split(/(?<=\w)\@/).first),
                  version: version.to_s,
                  package_manager: "npm_and_yarn",
                  requirements: []
                )
              end
            end
          end

          dependency_set
        end

        sig { returns(T::Hash[String, String]) }
        def source_urls
          urls = T.let({}, T::Hash[String, String])

          parsed.each do |reqs, details|
            version = Version.semver_for(details.version)
            url = version ? source_url_from_details(details.lookup_details) : nil
            next unless url

            reqs.split(", ").each do |req|
              name = package_name_for_descriptor(req)
              urls["#{name}@#{version}"] ||= url if name
            end
          end

          urls
        end

        sig do
          params(
            dependency_name: String,
            requirement: T.nilable(String),
            _manifest_name: String
          )
            .returns(T.nilable(Dependabot::Package::NpmLockfileDetails))
        end
        def details(dependency_name, requirement, _manifest_name)
          details_candidates =
            parsed
            .select { |k, _| k.split(/(?<=\w)\@/)[0] == dependency_name }

          # If there's only one entry for this dependency, use it, even if
          # the requirement in the lockfile doesn't match
          details = if details_candidates.one?
                      T.must(details_candidates.first).last
                    else
                      details_candidates.find do |descriptor_key, _|
                        descriptor_key_includes_requirement?(descriptor_key, dependency_name, requirement)
                      end&.last
                    end
          return if details.nil?

          details.lookup_details
        end

        private

        sig { params(value: Object).returns(T::Hash[String, Record]) }
        def parse_records(value)
          unless value.is_a?(Hash)
            raise DependencyFileNotParseable.new(@dependency_file.path, "yarn helper result must be an object")
          end

          records = T.let({}, T::Hash[String, Record])
          value.each_with_index do |(raw_key, data), index|
            key = T.cast(raw_key, Object)
            unless key.is_a?(String)
              raise DependencyFileNotParseable.new(@dependency_file.path, "yarn helper descriptors must be strings")
            end
            next if key == "__metadata"

            records[key] = Record.new(
              T.cast(data, Object),
              path: @dependency_file.path,
              context: "yarn helper result[#{index}]"
            )
          end
          records
        end

        sig { returns(T::Boolean) }
        def dealias_packages?
          @dealias_packages
        end

        sig { params(details: Dependabot::Package::NpmLockfileDetails).returns(T.nilable(String)) }
        def source_url_from_details(details)
          resolved = details.resolved
          return resolved if resolved && !resolved.empty?

          archive_url = details.resolution&.[](/__archiveUrl=([^&]+)/, 1)
          CGI.unescape(archive_url) if archive_url
        end

        sig { params(descriptor: String).returns(T.nilable(String)) }
        def package_name_for_descriptor(descriptor)
          return nil if workspace_package?(descriptor) || descriptor == "__metadata"

          if alias_package?(descriptor)
            return nil unless dealias_packages?

            extract_real_name_from_yarn_alias(descriptor)
          else
            descriptor.split(/(?<=\w)\@/).first
          end
        end

        sig do
          params(
            descriptor_key: String,
            dependency_name: String,
            requirement: T.nilable(String)
          )
            .returns(T::Boolean)
        end
        def descriptor_key_includes_requirement?(descriptor_key, dependency_name, requirement)
          return false unless requirement

          # Requirements can contain spaces; compare complete descriptors
          # rather than interpreting or truncating the range.
          descriptor_key.split(/ *, */).any? do |descriptor|
            descriptor == "#{dependency_name}@#{requirement}" || descriptor == "#{dependency_name}@npm:#{requirement}"
          end
        end

        sig { params(requirement: String).returns(T::Boolean) }
        def alias_package?(requirement)
          requirement.match?(/@npm:(.+@(?!npm))/)
        end

        # Examples:
        # - "my-fetch-factory@npm:fetch-factory@^0.0.1" → "fetch-factory"
        # - "my-pkg@npm:@scope/real-pkg@^1.0.0" → "@scope/real-pkg"
        sig { params(requirement: String).returns(T.nilable(String)) }
        def extract_real_name_from_yarn_alias(requirement)
          match = requirement.match(/@npm:(.+)$/)
          return nil unless match

          rest = T.must(match[1])
          if rest.start_with?("@")
            second_at = rest.index("@", 1)
            second_at ? rest[0...second_at] : rest
          else
            at_index = rest.index("@")
            at_index ? rest[0...at_index] : rest
          end
        end

        sig { params(requirement: String).returns(T::Boolean) }
        def workspace_package?(requirement)
          requirement.include?("@workspace:")
        end
      end
    end
  end
end
