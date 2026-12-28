# typed: strict
# frozen_string_literal: true

require "psych"
require "sorbet-runtime"
require "dependabot/docker/file_parser"

module Dependabot
  module AzurePipelines
    module ImageReferences
      extend T::Sig

      DOMAIN = Shared::SharedFileParser::DOMAIN
      REGISTRY = %r{(?<registry>(?:#{DOMAIN}|localhost|[a-z\d-]+(?=:\d+/))(?::\d+)?)}i
      IMAGE = %r{\A(?:#{REGISTRY}/)?#{Shared::SharedFileParser::IMAGE}
                 #{Docker::FileParser::TAG}?(?:@sha256:#{Docker::FileParser::DIGEST})?\z}x
      DOCKER_HUB = "registry.hub.docker.com"
      DOCKER_HUB_HOSTS = %w(docker.io index.docker.io registry-1.docker.io registry.hub.docker.com).freeze

      class Reference < T::Struct
        extend T::Sig

        const :node, Psych::Nodes::Scalar
        const :repository, String
        const :registry, T.nilable(String)
        const :tag, T.nilable(String)
        const :digest, T.nilable(String)
        const :endpoint, T::Boolean

        sig { returns(String) }
        def literal
          T.cast(node.value, String)
        end

        sig { returns(T::Boolean) }
        def requires_explicit_registry?
          endpoint && registry.nil?
        end

        sig { params(tag: T.nilable(String), digest: T.nilable(String)).returns(String) }
        def with_pin(tag:, digest:)
          [registry, repository].compact.join("/") +
            (tag ? ":#{tag}" : "") + (digest ? "@sha256:#{digest}" : "")
        end
      end

      sig { params(content: String).returns(T::Array[Reference]) }
      def self.in_yaml(content)
        document = T.cast(Psych.parse(content), T.nilable(Psych::Nodes::Document))
        root = mapping(document&.root)
        return [] unless pipeline_root?(root)

        resource_images(root) + ([root] + pipeline_jobs(root)).flat_map { |scope| job_images(scope) }
      end

      sig { params(registry: String).returns(String) }
      def self.normalized_registry(registry)
        hostname = registry.downcase
        DOCKER_HUB_HOSTS.include?(hostname) ? DOCKER_HUB : hostname
      end

      YamlMapping = T.type_alias { T::Hash[String, Psych::Nodes::Node] }

      sig { params(root: YamlMapping).returns(T::Boolean) }
      def self.pipeline_root?(root)
        root["extends"].is_a?(Psych::Nodes::Mapping) ||
          %w(steps jobs stages).any? { |key| entries(root[key]).any?(&:any?) }
      end
      private_class_method :pipeline_root?

      sig { params(root: YamlMapping).returns(T::Array[YamlMapping]) }
      def self.pipeline_jobs(root)
        stages = entries(root["stages"]).select { |stage| stage.key?("stage") }
        ([root] + stages).flat_map { |scope| entries(scope["jobs"]) }
                         .select { |job| job.key?("job") || job.key?("deployment") }
      end
      private_class_method :pipeline_jobs

      sig { params(root: YamlMapping).returns(T::Array[Reference]) }
      def self.resource_images(root)
        entries(mapping(root["resources"])["containers"]).filter_map do |resource|
          next unless resource.key?("container")
          next if scalar_value(resource["type"])&.casecmp?("acr")

          image_from(resource)
        end
      end
      private_class_method :resource_images

      sig do
        params(scope: YamlMapping)
          .returns(T::Array[Reference])
      end
      def self.job_images(scope)
        container = scope["container"]
        job_image = if container.is_a?(Psych::Nodes::Scalar)
                      pinned_reference(container, endpoint: false)
                    else
                      image_from(mapping(container))
                    end
        [job_image, *mapping(scope["services"]).values.map { |service| image_from(mapping(service)) }].compact
      end
      private_class_method :job_images

      sig { params(properties: YamlMapping).returns(T.nilable(Reference)) }
      def self.image_from(properties)
        local_image = properties["localImage"]
        return if local_image && scalar_value(local_image) != "false"

        endpoint = properties["endpoint"]
        endpoint_name = scalar_value(endpoint)
        return if endpoint && (endpoint_name.nil? || endpoint_name.empty? || endpoint_name.include?("$"))

        node = properties["image"]
        pinned_reference(node, endpoint: !endpoint.nil?) if node.is_a?(Psych::Nodes::Scalar)
      end
      private_class_method :image_from

      sig { params(node: Psych::Nodes::Scalar, endpoint: T::Boolean).returns(T.nilable(Reference)) }
      def self.pinned_reference(node, endpoint:)
        return unless node.start_line == node.end_line && node.anchor.nil? && node.tag.nil?

        match = IMAGE.match(scalar_value(node))
        return unless match

        tag = match[:tag]
        digest = match[:digest]
        return if digest.nil? && (tag.nil? || tag == "latest")

        Reference.new(
          node: node,
          repository: T.must(match[:image]),
          registry: match[:registry],
          tag: tag,
          digest: digest,
          endpoint: endpoint
        )
      end
      private_class_method :pinned_reference

      sig { params(node: T.nilable(Psych::Nodes::Node)).returns(T.nilable(String)) }
      def self.scalar_value(node)
        T.cast(node.value, String) if node.is_a?(Psych::Nodes::Scalar)
      end
      private_class_method :scalar_value

      sig { params(node: T.nilable(Psych::Nodes::Node)).returns(YamlMapping) }
      def self.mapping(node)
        return {} unless node.is_a?(Psych::Nodes::Mapping)

        children = T.cast(node.children, T::Array[Psych::Nodes::Node])
        children.each_slice(2).filter_map do |key, value|
          name = scalar_value(key)
          [name, value] if name && value
        end.to_h
      end
      private_class_method :mapping

      sig { params(node: T.nilable(Psych::Nodes::Node)).returns(T::Array[YamlMapping]) }
      def self.entries(node)
        return [] unless node.is_a?(Psych::Nodes::Sequence)

        T.cast(node.children, T::Array[Psych::Nodes::Node]).map { |child| mapping(child) }
      end
      private_class_method :entries
    end
  end
end
