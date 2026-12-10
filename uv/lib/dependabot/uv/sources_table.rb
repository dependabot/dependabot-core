# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "toml-rb"

require "dependabot/dependency_file"
require "dependabot/shared_helpers"
require "dependabot/python/file_parser/pep_dependency"
require "dependabot/python/file_parser/pyproject_document"
require "dependabot/uv/native_helpers"
require "dependabot/uv/name_normaliser"

module Dependabot
  module Uv
    # Where [tool.uv.sources] sits in a manifest's text. The parser decides which entries can be
    # rewritten and the file updater rewrites them, so both have to agree on the table's extent: over
    # the whole file a line of the same shape in another tool's table answers for either.
    module SourcesTable
      extend T::Sig

      # A trailing comment and a CRLF line ending both belong on this line, and neither should turn
      # the feature off without a word.
      HEADER = /^[ \t]*\[tool\.uv\.sources\][ \t]*(?:\#[^\r\n]*)?\r?$/
      NEXT_TABLE = /^[ \t]*\[/
      # Keys that limit a source to some environments, extras or dependency groups.
      SELECTOR_KEYS = %w(marker extra group).freeze
      INVALID_MARKER = Object.new.freeze
      Cache = T.type_alias { T::Hash[Dependabot::DependencyFile, T::Hash[String, Object]] }

      # What the rewrite anchors on: the key verbatim at the start of its line, and the tag it is
      # expected to carry. Both sides use this, so what the parser accepts is exactly what can be
      # rewritten - a shape only one of them understood is what turned a silent no-op into a job
      # failure.
      sig { params(key: String, ref: String).returns(Regexp) }
      def self.tag_regex(key, ref)
        # Quoting is the only legal TOML spelling for a name carrying a dot - zope.interface,
        # ruamel.yaml - so both the key and the inner `tag` are matched with or without quotes. The
        # `,` before `tag` is what stops the pattern latching onto the tail of another key.
        /
          (^[ \t]*["']?#{Regexp.escape(key)}["']?[ \t]*=[ \t]*
           \{(?:[^}]*?,)?[ \t]*["']?tag["']?[ \t]*=[ \t]*["'])
          #{Regexp.escape(ref)}
          (["'])
        /x
      end

      # The git-and-tag entries of a manifest that this file can rewrite, keyed as the author wrote
      # them. TomlRB is stricter than the tomli the Python helper uses, and this is the first time the
      # Ruby side reads a workspace member manifest, so one it rejects yields nothing rather than
      # failing the job.
      sig { params(file: Dependabot::DependencyFile).returns(T::Hash[String, T::Hash[Symbol, String]]) }
      def self.writable_for(file)
        document = Dependabot::Python::FileParser::PyprojectDocument.from_file(file)
        writable(T.must(file.content), document.uv_git_tag_sources)
      rescue Dependabot::DependencyFileNotParseable
        {}
      end

      # The names whose source leaves nothing for the parser to update: git and url sources it can't
      # resolve, and packages built from a workspace. A member also takes the workspace sources of
      # the root manifest for any name it doesn't source itself.
      sig do
        params(
          file: Dependabot::DependencyFile,
          sources: T::Hash[String, Object],
          root: T.nilable(Dependabot::DependencyFile),
          root_sources: T.nilable(T::Hash[String, Object])
        ).returns(T::Array[String])
      end
      def self.skipped_names(file, sources:, root: nil, root_sources: nil)
        names = Dependabot::Python::FileParser::PyprojectDocument.from_file(file).unresolvable_uv_source_names
        names += workspace_names(sources)
        return names if root.nil? || root.name == file.name

        own_keys = sources.keys.map { |name| NameNormaliser.normalise(name) }
        root_sources = T.must(root_sources)
        names + workspace_names(root_sources).reject { |name| own_keys.include?(NameNormaliser.normalise(name)) }
      end

      sig do
        params(
          file: Dependabot::DependencyFile,
          dependency: Dependabot::Python::FileParser::PepDependency,
          skipped_names: T::Array[String],
          root: T.nilable(Dependabot::DependencyFile),
          sources: T::Hash[String, Object],
          root_sources: T.nilable(T::Hash[String, Object])
        ).returns(T::Boolean)
      end
      def self.skip_requirement?(file, dependency, skipped_names, root, sources:, root_sources: nil)
        normalised_name = NameNormaliser.normalise(dependency.name)
        return true if skipped_names.include?(normalised_name)

        source = source_for(sources, normalised_name)
        source ||= source_for(T.must(root_sources), normalised_name) if root && root.name != file.name
        return false unless source

        workspace_only_source_for?(source, dependency)
      end

      sig do
        params(
          file: Dependabot::DependencyFile,
          dependencies: T::Array[Dependabot::Python::FileParser::PepDependency],
          root: T.nilable(Dependabot::DependencyFile),
          source_tables: T::Hash[Dependabot::DependencyFile, T::Hash[String, Object]]
        ).returns(T::Array[Dependabot::Python::FileParser::PepDependency])
      end
      def self.filter_requirements(file, dependencies, root:, source_tables:)
        sources = cached_sources(file, source_tables)
        root_sources = root && cached_sources(root, source_tables)
        unresolved_names = skipped_names(
          file,
          sources: sources,
          root: root,
          root_sources: root_sources
        )
        skipped = unresolved_names.map { |name| NameNormaliser.normalise(name) }

        dependencies.reject do |dependency|
          skip_requirement?(
            file,
            dependency,
            skipped,
            root,
            sources: sources,
            root_sources: root_sources
          )
        end
      end

      sig do
        params(
          manifest_files: T::Array[Dependabot::DependencyFile],
          dependency_name: String,
          source_path: T.nilable(String),
          lockfile: Dependabot::DependencyFile,
          sources_by_file: T::Hash[Dependabot::DependencyFile, T::Hash[String, Object]]
        ).returns(T::Boolean)
      end
      def self.workspace_checkout?(manifest_files, dependency_name, source_path, lockfile, sources_by_file)
        normalised_name = NameNormaliser.normalise(dependency_name)
        source_configs = T.let(
          {},
          T::Hash[Dependabot::DependencyFile, T.nilable(Object)]
        )
        manifest_files.each do |file|
          file_sources = sources_by_file[file]
          source_configs[file] = source_for(file_sources, normalised_name) if file_sources
        end
        sources_for_name = source_configs.values.compact
        return false unless sources_for_name.any? do |source|
          source_entries(source).any? { |entry| workspace_source?(entry["workspace"]) }
        end
        return true unless source_path

        manifest_files.none? do |file|
          path_source_matches?(file, source_configs[file], source_path, lockfile)
        end
      end

      sig do
        params(sources: T::Hash[String, Object], name: String).returns(T.nilable(Object))
      end
      def self.source_for(sources, name)
        sources.find { |source_name, _value| NameNormaliser.normalise(source_name) == name }&.last
      end

      sig do
        params(source: Object, dependency: Dependabot::Python::FileParser::PepDependency)
          .returns(T::Boolean)
      end
      def self.workspace_only_source_for?(source, dependency)
        entries = T.let(source.is_a?(Array) ? source : [source], T::Array[Object])
        matching_entries = entries.filter_map do |raw_entry|
          next unless raw_entry.is_a?(Hash)

          entry = T.let(raw_entry, T::Hash[String, Object])
          next unless source_entry_matches_requirement?(entry, dependency)

          entry
        end
        matching_entries.any? && matching_entries.all? { |entry| workspace_source?(entry["workspace"]) }
      end

      sig do
        params(
          entry: T::Hash[String, Object],
          dependency: Dependabot::Python::FileParser::PepDependency
        ).returns(T::Boolean)
      end
      def self.source_entry_matches_requirement?(entry, dependency)
        return false if entry.key?("group") && !selector_matches?(entry["group"], dependency.dependency_group)
        return false if entry.key?("extra") && !selector_matches?(entry["extra"], dependency.optional_dependency_group)

        source_marker = entry["marker"]
        requirement_marker = dependency.markers
        return true unless entry.key?("marker")
        return false unless source_marker.is_a?(String) && requirement_marker

        marker_implies?(requirement_marker, source_marker)
      end

      sig { params(requirement_marker: String, source_marker: String).returns(T::Boolean) }
      def self.marker_implies?(requirement_marker, source_marker)
        return true if requirement_marker == source_marker

        requirement_clauses = marker_conjunctions(requirement_marker)
        source_clauses = marker_conjunctions(source_marker)
        return false unless requirement_clauses && source_clauses

        source_clauses.all? { |clause| requirement_clauses.include?(clause) }
      end

      sig { params(marker: String).returns(T.nilable(T::Array[String])) }
      def self.marker_conjunctions(marker)
        clauses = T.let([], T::Array[String])
        clause_start = 0
        quote = T.let(nil, T.nilable(Integer))
        index = 0

        while index < marker.bytesize
          byte = T.must(marker.getbyte(index))
          if quote
            quote = nil if byte == quote
            index += 1 if byte == 92
          elsif byte == 34 || byte == 39
            quote = byte
          elsif unsupported_marker_logic?(marker, index, byte)
            return nil
          elsif marker_conjunction_at?(marker, index)
            clauses << T.must(marker.byteslice(clause_start, index - clause_start))
            index += 5
            clause_start = index
            next
          end
          index += 1
        end

        clauses << T.must(marker.byteslice(clause_start, marker.bytesize - clause_start))
        clauses
      end

      sig { params(marker: String, index: Integer, byte: Integer).returns(T::Boolean) }
      def self.unsupported_marker_logic?(marker, index, byte)
        byte == 40 || byte == 41 || marker.byteslice(index, 4) == " or "
      end

      sig { params(marker: String, index: Integer).returns(T::Boolean) }
      def self.marker_conjunction_at?(marker, index)
        marker.byteslice(index, 5) == " and "
      end

      sig { params(source_selector: Object, requirement_group: T.nilable(String)).returns(T::Boolean) }
      def self.selector_matches?(source_selector, requirement_group)
        return false unless source_selector.is_a?(String) && requirement_group

        NameNormaliser.normalise(source_selector) == NameNormaliser.normalise(requirement_group)
      end

      # The names sourced only from a workspace, either this one (`workspace = true`) or another one
      # given by path. uv builds those from a checkout, never from an index. Where an index is also
      # named, or every workspace entry is limited to a marker, extra or group, uv resolves from an
      # index elsewhere, so there is still a release to update to and the name is left alone.
      sig { params(sources: T::Hash[String, Object]).returns(T::Array[String]) }
      def self.workspace_names(sources)
        sources.filter_map do |name, config|
          # uv accepts either a single source or a list of them, each with its own markers.
          entries = T.let(config.is_a?(Array) ? config : [config], T::Array[Object])
          hashes = entries.grep(Hash)
          next unless hashes.length == entries.length
          next unless hashes.all? { |entry| workspace_source?(T.cast(entry["workspace"], Object)) }

          name if hashes.any? { |entry| SELECTOR_KEYS.none? { |key| entry.key?(key) } }
        end
      end

      sig { params(value: Object).returns(T::Boolean) }
      def self.workspace_source?(value)
        value == true || (value.is_a?(String) && !value.empty?)
      end

      sig { params(config: Object).returns(T::Array[T::Hash[String, Object]]) }
      def self.source_entries(config)
        entries = T.let(config.is_a?(Array) ? config : [config], T::Array[Object])
        entries.grep(Hash)
      end

      sig do
        params(sources: T::Hash[String, Object])
          .returns(T::Array[T::Hash[String, Object]])
      end
      def self.workspace_source_entries(sources)
        sources.values.flat_map do |config|
          source_entries(config).select { |entry| workspace_source?(entry["workspace"]) }
        end
      end

      sig do
        params(
          file: Dependabot::DependencyFile,
          config: T.nilable(Object),
          source_path: String,
          lockfile: Dependabot::DependencyFile
        ).returns(T::Boolean)
      end
      def self.path_source_matches?(file, config, source_path, lockfile)
        return false unless config

        source_entries(config).any? do |entry|
          path = entry["path"]
          path.is_a?(String) &&
            File.expand_path(path, File.dirname(file.name)) ==
              File.expand_path(source_path, File.dirname(lockfile.name))
        end
      end

      private_class_method(
        :source_for,
        :workspace_only_source_for?,
        :source_entry_matches_requirement?,
        :selector_matches?,
        :source_entries,
        :workspace_source_entries,
        :path_source_matches?
      )

      # The manifest's [tool.uv.sources] table, keyed by name as written.
      sig do
        params(
          file: Dependabot::DependencyFile,
          source_tables: T::Hash[Dependabot::DependencyFile, T::Hash[String, Object]]
        ).returns(T::Hash[String, Object])
      end
      def self.cached_sources(file, source_tables)
        source_tables[file] ||= sources(file)
      end

      sig { params(file: Dependabot::DependencyFile).returns(T::Hash[String, Object]) }
      def self.sources(file)
        table = T.let(T.cast(TomlRB.parse(T.must(file.content)), Object), Object)
        %w(tool uv sources).each do |key|
          return {} unless table.is_a?(Hash)

          table = T.cast(table[key], Object)
        end
        return {} unless table.is_a?(Hash)

        result = T.let({}, T::Hash[String, Object])
        table.each do |raw_name, config|
          name = T.cast(raw_name, Object)
          result[name] = T.cast(config, Object) if name.is_a?(String)
        end
        canonicalize_source_markers(result)
      end

      sig { params(sources: T::Hash[String, Object]).returns(T::Hash[String, Object]) }
      def self.canonicalize_source_markers(sources)
        entries = workspace_source_entries(sources)
        markers = entries.filter_map do |entry|
          marker = entry["marker"]
          marker if marker.is_a?(String)
        end
        return sources if markers.empty?

        normalized_markers = normalize_workspace_markers(markers, entries)
        return sources unless normalized_markers

        marker_index = 0
        entries.each do |entry|
          next unless entry["marker"].is_a?(String)

          entry["marker"] = normalized_markers[marker_index] || INVALID_MARKER
          marker_index += 1
        end
        sources
      end

      sig do
        params(markers: T::Array[String], entries: T::Array[T::Hash[String, Object]])
          .returns(T.nilable(T::Array[T.nilable(String)]))
      end
      def self.normalize_workspace_markers(markers, entries)
        normalize_markers(markers)
      rescue Dependabot::SharedHelpers::HelperSubprocessFailed
        entries.each do |entry|
          entry["marker"] = nil if entry["marker"].is_a?(String)
        end
        nil
      end

      sig { params(markers: T::Array[String]).returns(T::Array[T.nilable(String)]) }
      def self.normalize_markers(markers)
        result = SharedHelpers.run_helper_subprocess(
          command: "pyenv exec python3 #{NativeHelpers.python_helper_path}",
          function: "normalize_markers",
          args: [markers]
        )
        unless valid_marker_result?(result, markers.length)
          raise TypeError, "Normalized uv source markers must be strings or nil"
        end

        T.cast(result, T::Array[T.nilable(String)])
      end

      sig { params(result: Object, marker_count: Integer).returns(T::Boolean) }
      def self.valid_marker_result?(result, marker_count)
        result.is_a?(Array) && result.length == marker_count &&
          result.all? { |marker| marker.nil? || marker.is_a?(String) }
      end

      # The entries of `sources` this file can rewrite. Reporting a moved ref for one it cannot reach
      # would fail the job, where before the pin was never updated.
      sig do
        params(content: String, sources: T::Hash[String, T::Hash[Symbol, String]])
          .returns(T::Hash[String, T::Hash[Symbol, String]])
      end
      def self.writable(content, sources)
        found = span(content)
        return {} unless found

        table = found[1]
        sources.select { |key, source| table.match?(tag_regex(key, T.must(source[:ref]))) }
      end

      # The table's own text, and the range it occupies in the manifest.
      sig { params(content: String).returns(T.nilable([T::Range[Integer], String])) }
      def self.span(content)
        header = content.match(HEADER)
        return nil unless header

        from = header.end(0)
        rest = content[from..] || ""
        nxt = rest.match(NEXT_TABLE)
        to = nxt ? from + nxt.begin(0) : content.length
        [Range.new(from, to, true), T.must(content[from...to])]
      end
    end
  end
end
