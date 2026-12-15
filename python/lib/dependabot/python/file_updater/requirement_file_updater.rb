# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/python/requirement_parser"
require "dependabot/python/file_updater"
require "dependabot/shared_helpers"
require "dependabot/python/native_helpers"

module Dependabot
  module Python
    class FileUpdater
      class RequirementFileUpdater
        extend T::Sig

        RequirementChange = T.type_alias do
          [Dependabot::Dependency, Dependabot::DependencyRequirement, T.nilable(Dependabot::DependencyRequirement)]
        end

        require_relative "requirement_replacer"

        sig { returns(T::Array[Dependabot::Dependency]) }
        attr_reader :dependencies

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        attr_reader :dependency_files

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig do
          params(
            dependencies: T::Array[Dependabot::Dependency],
            dependency_files: T::Array[Dependabot::DependencyFile],
            credentials: T::Array[Dependabot::Credential],
            index_urls: T.nilable(T::Array[T.nilable(String)])
          ).void
        end
        def initialize(dependencies:, dependency_files:, credentials:, index_urls: nil)
          @dependencies = dependencies
          @dependency_files = dependency_files
          @credentials = credentials
          @index_urls = index_urls
          @updated_dependency_files = T.let(nil, T.nilable(T::Array[Dependabot::DependencyFile]))
        end

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def updated_dependency_files
          @updated_dependency_files ||= fetch_updated_dependency_files
        end

        private

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        def fetch_updated_dependency_files
          updated_contents = T.let({}, T::Hash[String, String])

          unique_requirement_changes.each do |changed_dependency, new_req, old_req|
            filename = T.must(new_req.file)
            content = updated_contents[filename] || T.must(T.must(get_original_file(filename)).content)
            updated_contents[filename] =
              updated_requirement_or_setup_file_content(content, changed_dependency, new_req, old_req)
          end

          updated_contents.filter_map do |filename, content|
            file = T.must(get_original_file(filename)).dup
            next if content == T.must(file.content)

            file.content = content
            file
          end
        end

        # Deduplicates requirements for a dependency that share the same file and requirement strings.
        # The replacer's regex matches all extras variants at once, so one call per
        # unique (dependency, file, old_requirement, new_requirement) is sufficient.
        sig { returns(T::Array[RequirementChange]) }
        def unique_requirement_changes
          changes = dependencies.flat_map do |changed_dependency|
            previous_reqs = changed_dependency.previous_requirements || []
            changed_dependency.requirements.each_with_index.filter_map do |new_req, index|
              old_req = matching_previous_requirement(changed_dependency, new_req, previous_reqs, index)
              next if new_req == old_req

              T.let([changed_dependency, new_req, old_req], RequirementChange)
            end
          end

          changes.uniq do |changed_dependency, new_req, old_req|
            [changed_dependency.name, new_req.file, old_req&.requirement, new_req.requirement]
          end
        end

        # Requirements and previous requirements are built in the same order, so
        # pair them by position. The same package can be declared more than once
        # in one file and group (e.g. with different environment markers), so
        # matching on file and groups alone can pick the wrong declaration.
        sig do
          params(
            dependency: Dependabot::Dependency,
            new_req: Dependabot::DependencyRequirement,
            previous_reqs: T::Array[Dependabot::DependencyRequirement],
            index: Integer
          ).returns(T.nilable(Dependabot::DependencyRequirement))
        end
        def matching_previous_requirement(dependency, new_req, previous_reqs, index)
          positional = previous_reqs[index]
          if previous_reqs.length == dependency.requirements.length &&
             positional&.file == new_req.file && positional&.groups == new_req.groups
            return positional
          end

          previous_reqs.find { |r| r.file == new_req.file && r.groups == new_req.groups }
        end

        sig do
          params(
            content: String,
            dependency: Dependabot::Dependency,
            new_req: Dependabot::DependencyRequirement,
            old_req: T.nilable(Dependabot::DependencyRequirement)
          ).returns(String)
        end
        def updated_requirement_or_setup_file_content(content, dependency, new_req, old_req)
          # A version specifier is optional in Python packaging (PEP 508, pip
          # requirements format, PEP 621 / [tool.uv.sources]). When the new
          # requirement carries none there is nothing to rewrite, so leave the
          # file untouched rather than forcing nil through the replacer.
          new_requirement = new_req.requirement_string
          return content unless new_requirement

          RequirementReplacer.new(
            content: content,
            dependency_name: dependency.name,
            old_requirement: old_req&.requirement_string,
            new_requirement: new_requirement,
            new_hash_version: dependency.version,
            index_urls: @index_urls,
            dependency_file_name: new_req.file
          ).updated_content
        end

        sig { params(filename: String).returns(T.nilable(Dependabot::DependencyFile)) }
        def get_original_file(filename)
          dependency_files.find { |f| f.name == filename }
        end
      end
    end
  end
end
