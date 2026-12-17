# typed: strict
# frozen_string_literal: true

require "dependabot/dependency_file"
require "dependabot/npm_and_yarn/file_parser"
require "dependabot/npm_and_yarn/helpers"
require "dependabot/package/npm_lockfile_details"
require "sorbet-runtime"

module Dependabot
  module NpmAndYarn
    class FileParser < Dependabot::FileParsers::Base
      class LockfileParser
        extend T::Sig

        require "dependabot/npm_and_yarn/file_parser/yarn_lock"
        require "dependabot/npm_and_yarn/file_parser/pnpm_lock"
        require "dependabot/npm_and_yarn/file_parser/json_lock"

        # npm gives npm-shrinkwrap.json precedence over package-lock.json when both exist
        DEFAULT_LOCKFILES = %w(npm-shrinkwrap.json package-lock.json yarn.lock pnpm-lock.yaml).freeze

        LockFile = T.type_alias { T.any(JsonLock, YarnLock, PnpmLock) }

        sig { params(dependency_files: T::Array[DependencyFile], dealias_packages: T::Boolean).void }
        def initialize(dependency_files:, dealias_packages: false)
          @dependency_files = dependency_files
          @dealias_packages = dealias_packages
        end

        sig { returns(Dependabot::FileParsers::Base::DependencySet) }
        def parse_set
          dependency_set = Dependabot::FileParsers::Base::DependencySet.new

          # NOTE: The DependencySet will de-dupe our dependencies, so they
          # end up unique by name. That's not a perfect representation of
          # the nested nature of JS resolution, but it makes everything work
          # comparably to other flat-resolution strategies
          (yarn_locks + pnpm_locks + package_locks + shrinkwraps).each do |file|
            dependency_set += lockfile_for(file).dependencies
          end

          dependency_set
        end

        sig { returns(T::Array[Dependency]) }
        def parse
          Helpers.dependencies_with_all_versions_metadata(parse_set)
        end

        sig { returns(T::Hash[String, String]) }
        def source_urls
          urls = T.let({}, T::Hash[String, String])

          (yarn_locks + pnpm_locks + package_locks + shrinkwraps).each do |file|
            lockfile_for(file).source_urls.each do |key, url|
              urls[key] ||= url
            end
          end

          urls
        end

        sig do
          params(dependency_name: String, requirement: T.nilable(String), manifest_name: String)
            .returns(T.nilable(Dependabot::Package::NpmLockfileDetails))
        end
        def lockfile_details(dependency_name:, requirement:, manifest_name:)
          details = T.let(nil, T.nilable(Dependabot::Package::NpmLockfileDetails))
          potential_lockfiles_for_manifest(manifest_name).each do |lockfile|
            details = lockfile_for(lockfile).details(dependency_name, requirement, manifest_name)

            break if details
          end

          details
        end

        private

        sig { returns(T::Array[DependencyFile]) }
        attr_reader :dependency_files

        sig { params(manifest_filename: String).returns(T::Array[DependencyFile]) }
        def potential_lockfiles_for_manifest(manifest_filename)
          dir_name = File.dirname(manifest_filename)
          possible_lockfile_names = DEFAULT_LOCKFILES.map do |f|
            Pathname.new(File.join(dir_name, f)).cleanpath.to_path
          end + DEFAULT_LOCKFILES

          possible_lockfile_names.uniq
                                 .filter_map { |nm| dependency_files.find { |f| f.name == nm } }
                                 .reject { |f| shadowed_package_lock?(f) }
        end

        sig { params(file: DependencyFile).returns(LockFile) }
        def lockfile_for(file)
          @lockfiles ||= T.let({}, T.nilable(T::Hash[String, LockFile]))
          @lockfiles[file.name] ||= case file.name
                                    when *package_locks.map(&:name), *shrinkwraps.map(&:name)
                                      JsonLock.new(file, dealias_packages: @dealias_packages)
                                    when *yarn_locks.map(&:name)
                                      YarnLock.new(file, dealias_packages: @dealias_packages)
                                    when *pnpm_locks.map(&:name)
                                      PnpmLock.new(file, dealias_packages: @dealias_packages)
                                    else
                                      raise "Unexpected lockfile: #{file.name}"
                                    end
        end

        sig { params(extension: String).returns(T::Array[DependencyFile]) }
        def select_files_by_extension(extension)
          dependency_files.select { |f| f.name.end_with?(extension) }
        end

        sig { returns(T::Array[DependencyFile]) }
        def package_locks
          @package_locks ||= T.let(
            select_files_by_extension("package-lock.json").reject { |file| shadowed_package_lock?(file) },
            T.nilable(T::Array[DependencyFile])
          )
        end

        # npm ignores a package-lock.json when an npm-shrinkwrap.json sits in the same directory
        sig { params(file: DependencyFile).returns(T::Boolean) }
        def shadowed_package_lock?(file)
          return false unless file.name.end_with?("package-lock.json")

          shrinkwrap_name = Pathname.new(File.join(File.dirname(file.name), "npm-shrinkwrap.json")).cleanpath.to_path
          dependency_files.any? { |f| f.name == shrinkwrap_name }
        end

        sig { returns(T::Array[DependencyFile]) }
        def pnpm_locks
          @pnpm_locks ||= T.let(select_files_by_extension("pnpm-lock.yaml"), T.nilable(T::Array[DependencyFile]))
        end

        sig { returns(T::Array[DependencyFile]) }
        def yarn_locks
          @yarn_locks ||= T.let(select_files_by_extension("yarn.lock"), T.nilable(T::Array[DependencyFile]))
        end

        sig { returns(T::Array[DependencyFile]) }
        def shrinkwraps
          @shrinkwraps ||= T.let(select_files_by_extension("npm-shrinkwrap.json"), T.nilable(T::Array[DependencyFile]))
        end

        sig { returns(T.class_of(Dependabot::NpmAndYarn::Version)) }
        def version_class
          NpmAndYarn::Version
        end
      end
    end
  end
end
