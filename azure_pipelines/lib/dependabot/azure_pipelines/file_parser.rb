# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "yaml"

require "dependabot/dependency"
require "dependabot/errors"
require "dependabot/file_parsers"
require "dependabot/file_parsers/base"

require "dependabot/azure_pipelines/constants"
require "dependabot/azure_pipelines/image_references"
require "dependabot/azure_pipelines/package_manager"
require "dependabot/shared/utils/credentials_finder"
# DependencySet compares versions when it merges two occurrences of the same task,
# which needs the version class registered.
require "dependabot/azure_pipelines/version"

module Dependabot
  module AzurePipelines
    class FileParser < Dependabot::FileParsers::Base
      extend T::Sig

      require "dependabot/file_parsers/base/dependency_set"

      sig { override.returns(T::Array[Dependabot::Dependency]) }
      def parse
        tasks = DependencySet.new
        images = DependencySet.new

        dependency_files.each do |file|
          parse_file(file).each do |dependency|
            (dependency.package_manager == "docker" ? images : tasks) << dependency
          end
        end

        tasks.dependencies + images.dependencies
      end

      sig { returns(Ecosystem) }
      def ecosystem
        @ecosystem ||= T.let(
          Ecosystem.new(name: ECOSYSTEM, package_manager: PackageManager.new),
          T.nilable(Ecosystem)
        )
      end

      private

      sig { override.void }
      def check_required_files
        return if dependency_files.any?

        raise "No dependency files!"
      end

      sig { params(file: Dependabot::DependencyFile).returns(T::Array[Dependabot::Dependency]) }
      def parse_file(file)
        content = file.content
        return [] if content.nil? || content.strip.empty?

        parsed = YAML.safe_load(content, aliases: true, permitted_classes: [Date, Time])
        task_references(parsed).filter_map { |reference| build_dependency(reference, file) } +
          ImageReferences.in_yaml(content).filter_map { |reference| build_image_dependency(reference, file) }
      rescue Psych::Exception => e
        raise Dependabot::DependencyFileNotParseable.new(file.path, e.message)
      end

      sig do
        params(reference: ImageReferences::Reference, file: Dependabot::DependencyFile)
          .returns(T.nilable(Dependabot::Dependency))
      end
      def build_image_dependency(reference, file)
        if reference.requires_explicit_registry?
          Dependabot.logger.warn(
            "Skipping image #{reference.literal} in #{file.path}: " \
            "include the registry hostname in image when using a service connection"
          )
          return
        end

        registry = ImageReferences.normalized_registry(reference.registry || default_registry)
        docker_hub = registry == ImageReferences::DOCKER_HUB
        repository = reference.repository
        repository = "library/#{repository}" if docker_hub && !repository.include?("/")
        source = { registry: registry, repository: repository, tag: reference.tag, digest: reference.digest }.compact
        Dependency.new(
          name: "#{docker_hub ? 'docker.io' : registry}/#{repository}",
          package_manager: "docker",
          version: reference.tag || reference.digest,
          requirements: [{
            requirement: nil,
            file: file.name,
            groups: [],
            source: source,
            metadata: { image: reference.literal }
          }]
        )
      end

      sig { returns(String) }
      def default_registry
        @default_registry ||= T.let(
          Shared::Utils::CredentialsFinder.new(credentials).base_registry || ImageReferences::DOCKER_HUB,
          T.nilable(String)
        )
      end

      # Task references occur in step lists, including deployment hooks and
      # stepList parameter defaults. Requiring a mapping to be an entry in one of
      # those lists avoids treating arbitrary arrays of objects as task steps.
      sig { params(node: T.anything, in_step_list: T::Boolean).returns(T::Array[String]) }
      def task_references(node, in_step_list: false)
        case node
        when Hash
          task = node["task"]
          references = in_step_list && task.is_a?(String) ? [task] : []
          step_list_parameter = node["type"] == "stepList"
          references + node.each_with_object([]) do |(key, value), nested|
            child_is_step_list = key == "steps" || (step_list_parameter && key == "default")
            nested.concat(task_references(value, in_step_list: child_is_step_list))
          end
        when Array
          node.flat_map { |value| task_references(value, in_step_list: in_step_list) }
        else
          []
        end
      end

      sig do
        params(reference: String, file: Dependabot::DependencyFile)
          .returns(T.nilable(Dependabot::Dependency))
      end
      def build_dependency(reference, file)
        match = TASK_REFERENCE_PATTERN.match(reference.strip)
        return nil unless match

        name = T.must(match[:name])
        version = T.must(match[:version])

        # A name or version built from a template expression only resolves at runtime.
        return nil if name.match?(TEMPLATE_EXPRESSION_PATTERN)
        return nil unless version.match?(TASK_VERSION_PATTERN)

        Dependabot::Dependency.new(
          name: name,
          version: version,
          package_manager: PACKAGE_MANAGER,
          requirements: [{
            requirement: version,
            file: file.name,
            source: nil,
            groups: []
          }]
        )
      end
    end
  end
end

Dependabot::FileParsers.register("azure_pipelines", Dependabot::AzurePipelines::FileParser)
