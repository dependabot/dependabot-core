# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/file_updaters"
require "dependabot/file_updaters/base"
require "dependabot/flux_helmrelease/manifest"
require "dependabot/flux_helmrelease/pinned_charts"

module Dependabot
  module FluxHelmrelease
    class FileUpdater < Dependabot::FileUpdaters::Base
      extend T::Sig

      # A chart version to rewrite: the scalar holding it, and its old and new
      # values.
      class Edit < T::Struct
        const :node, Psych::Nodes::Scalar
        const :old_version, String
        const :new_version, String
      end

      sig { override.returns(T::Array[Dependabot::DependencyFile]) }
      def updated_dependency_files
        updated_files = dependency_files.filter_map do |file|
          next unless dependencies.any? { |dependency| requirement_changed?(file, dependency) }

          content = updated_content(file)
          next if content == file.content

          updated_file(file: file, content: content)
        end

        raise "No files changed!" if updated_files.none?

        updated_files
      end

      private

      sig { override.void }
      def check_required_files
        return if dependency_files.any?

        raise "No Flux HelmRelease manifests!"
      end

      sig { params(file: Dependabot::DependencyFile).returns(String) }
      def updated_content(file)
        lines = T.must(file.content).lines

        # Apply edits from the end of the file backwards, so that rewriting
        # one scalar never shifts the position of another we still have to
        # rewrite (e.g. two flow-style releases on a single line).
        edits_for(file)
          .sort_by { |edit| [edit.node.start_line, edit.node.start_column] }
          .reverse_each { |edit| apply_edit(file, lines, edit) }

        lines.join
      end

      sig { params(file: Dependabot::DependencyFile).returns(T::Array[Edit]) }
      def edits_for(file)
        pinned_charts.filter_map do |pin|
          next unless pin.file == file.name

          new_version = new_version_for(pin)
          next unless new_version && new_version != pin.version

          Edit.new(node: pin.node, old_version: pin.written_as(pin.version), new_version: pin.written_as(new_version))
        end
      end

      # The updated version for a pinned chart, if one of the dependencies we
      # are updating previously required exactly this version, from the same
      # file and the same source.
      sig { params(pin: PinnedCharts::PinnedChart).returns(T.nilable(String)) }
      def new_version_for(pin)
        dependencies.each do |dependency|
          next unless dependency.name == pin.chart

          dependency.requirements.zip(T.must(dependency.previous_requirements)).each do |new_req, old_req|
            next unless old_req
            next unless new_req.file == pin.file && old_req.file == pin.file
            next unless old_req.requirement_string == pin.version
            next unless old_req.source_string("type") == pin.source_type
            next unless old_req.source_string("url") == pin.source_url

            return new_req.requirement_string
          end
        end

        nil
      end

      sig { params(file: Dependabot::DependencyFile, lines: T::Array[String], edit: Edit).void }
      def apply_edit(file, lines, edit)
        node = edit.node
        line = lines[node.start_line]
        unless line && node.start_line == node.end_line
          raise "Unexpected chart version format in #{file.name} at line #{node.start_line + 1}"
        end

        # The node's span includes any quotes, which we want to preserve.
        segment = line[node.start_column...node.end_column].to_s
        unless segment.include?(edit.old_version)
          raise "Expected to find chart version #{edit.old_version} in #{file.name} at line #{node.start_line + 1}"
        end

        lines[node.start_line] = T.must(line[0...node.start_column]) +
                                 segment.sub(edit.old_version, edit.new_version) +
                                 T.must(line[node.end_column..])
      end

      # Resolved across all files, since a release and the source it
      # references may live in different files.
      sig { returns(T::Array[PinnedCharts::PinnedChart]) }
      def pinned_charts
        @pinned_charts ||= T.let(
          PinnedCharts.new(dependency_files.map { |file| Manifest.new(file) }).all,
          T.nilable(T::Array[PinnedCharts::PinnedChart])
        )
      end
    end
  end
end

Dependabot::FileUpdaters.register("flux_helmrelease", Dependabot::FluxHelmrelease::FileUpdater)
