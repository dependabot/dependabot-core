# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/experiments"
require "dependabot/docker/tag"

module Dependabot
  module Docker
    # Substitutes the defaults of global ARGs (those before the first FROM) into the image
    # reference of each FROM line, and remembers where every character was written, so an update
    # to the expanded reference can be written back to the FROM line or to the ARG default.
    # https://docs.docker.com/reference/dockerfile/#understand-how-arg-and-from-interact
    #
    # A FROM line is expanded only when any update to its tag or digest can be written back: the
    # parser reads the whole reference, the version in its tag and its digest each come from one
    # place, and an ARG that place belongs to feeds no other part of the reference and no FROM line
    # with another reference. Nor is it expanded when a FROM line or another global ARG uses that ARG
    # in a way that is not expanded here, such as ${NAME:-word} or --platform=$NAME, or when a digest
    # would be pinned to an image whose name or tag can be changed with --build-arg.
    class GlobalArgExpansion
      extend T::Sig

      FROM_INSTRUCTION = /\A\s*FROM\s/i
      # The parser and updater don't read an indented FROM line, so it is not expanded, and an ARG it uses
      # counts as used elsewhere.
      FROM_REFERENCE = /\AFROM\s+(?:--platform=\S+\s+)?(?<reference>\S+)/i
      ARG_INSTRUCTION = /\A\s*ARG\s/i
      # Lines are read one at a time, so a file is not expanded when a FROM line continues before its
      # image reference ends (`FROM \` or `FROM image:\`), or when a line before the first FROM continues.
      # A file with an `# escape=` directive is not expanded either, since these checks assume `\`.
      CONTINUED_FROM_LINE = /\A\s*FROM(?:\s+--platform=\S+)?(?:\s*|\s+\S*[^\s\\])\\\s*\z/i
      ESCAPE_DIRECTIVE = /\A\s*#\s*escape\s*=/i
      # Comments don't continue onto the next line.
      CONTINUED_INSTRUCTION = /\A\s*[^#\s].*\\\s*\z/
      UNSUPPORTED_HEADER_LINE = /#{ESCAPE_DIRECTIVE}|#{CONTINUED_INSTRUCTION}/
      # BuildKit keeps an earlier default when an ARG is redeclared without one.
      ARG_WITHOUT_DEFAULT = /\A\s*ARG\s+[A-Za-z_]\w*\s*\z/i
      # One declaration whose default BuildKit uses as written: bare or quoted, without
      # whitespace, substitutions or escapes.
      ARG_WITH_DEFAULT = /
        \A\s*ARG\s+(?<name>[A-Za-z_]\w*)=
        (?:"(?<double_quoted>[^\s"$\\]*)"|'(?<single_quoted>[^\s'$\\]*)'|(?<bare>[^\s"'$\\]*))
        \s*\z
      /ix
      VALUE_GROUPS = %w(double_quoted single_quoted bare).freeze
      NO_DEFAULT = "it uses no global ARG with a default that can be substituted"
      REFERENCE = /\$(?:\{(?<braced>[A-Za-z_]\w*)\}|(?<bare>[A-Za-z_]\w*))/
      # Any use of an ARG, including the forms with a modifier that REFERENCE leaves alone.
      MENTION = /\$\{?(?<name>[A-Za-z_]\w*)/

      # Dependabot treats `v1.2.3` and `1.2.3` as the same version, so an update can add or drop the `v`.
      OPTIONAL_V = /(?<=[:-])v\z/i

      # Text that appears at `start` in an expanded line and is written at `line`, `column`,
      # in the FROM line itself or, when `arg` is set, in that ARG's default.
      class Run < T::Struct
        extend T::Sig

        const :text, String
        const :start, Integer
        const :line, Integer
        const :column, Integer
        const :arg, T.nilable(String)

        sig { returns(Integer) }
        def finish
          start + text.length
        end
      end

      class ExpandedLine < T::Struct
        extend T::Sig

        const :text, String
        const :runs, T::Array[Run]
        const :reference, T::Range[Integer]

        sig { returns(String) }
        def reference_text
          T.must(text[reference])
        end
      end

      class Default < T::Struct
        const :value, String
        const :line, Integer
        const :column, Integer
      end

      EditKey = T.type_alias { [Integer, Integer, Integer] } # line, column, length
      Edit = T.type_alias { [EditKey, String] }
      # The name, ":tag" and "@digest" of an image reference.
      Components = T.type_alias { [T::Range[Integer], T::Range[Integer], T::Range[Integer]] }

      # The FROM lines whose image reference uses an ARG but are left as written, by line index,
      # with the reason.
      sig { returns(T::Hash[Integer, String]) }
      attr_reader :skipped

      # `image_spec` is FileParser::IMAGE_SPEC. A FROM line is expanded only if the pattern matches the
      # entire reference after substitution, because the parser would otherwise report part of it, for
      # example `localhost:5000/app:1.0` as image `localhost` with tag `5000`.
      sig { params(content: String, image_spec: Regexp).void }
      def initialize(content, image_spec:)
        @image_spec = image_spec
        @lines = T.let(content.lines, T::Array[String])
        @expanded = T.let({}, T::Hash[Integer, ExpandedLine])
        @skipped = T.let({}, T::Hash[Integer, String])
        return unless Dependabot::Experiments.enabled?(:docker_global_args)

        file_reason = file_skip_reason
        candidates = file_reason ? {} : expand_from_lines(global_defaults)
        unexpanded = candidates.empty? ? [] : unexpanded_mentions
        from_lines_with_args.each do |index|
          line = candidates.fetch(index, nil)
          reason = file_reason || (line ? skip_reason(line, candidates.values, unexpanded) : NO_DEFAULT)
          if reason
            @skipped[index] = reason
          elsif line
            @expanded[index] = line
          end
        end
      end

      sig { returns(String) }
      def content
        @lines.each_with_index.map { |line, index| @expanded[index]&.text || line }.join
      end

      # The lines of `content` without the FROM lines in `skipped`. The parser would read `node:20${VARIANT}` as
      # `node:20`, which the updater can't find in the file.
      sig { returns(T::Array[String]) }
      def lines_with_expanded_args
        content.lines.each_with_index.filter_map { |line, index| line unless @skipped.key?(index) }
      end

      # Maps `updated`, an edit of `content` that changes only tags and digests of image
      # references, back onto the Dockerfile.
      sig { params(updated: String).returns(String) }
      def write_back(updated)
        lines = updated.lines
        edits = T.let({}, T::Hash[EditKey, String])
        @expanded.each do |index, expanded|
          new_line = T.must(lines[index])
          lines[index] = T.must(@lines[index])
          edits_for(expanded, new_line).each do |key, text|
            raise conflict_error(expanded) if edits.fetch(key, text) != text

            edits[key] = text
          end
        end
        apply(lines, edits)
      end

      private

      # Why the whole file is left as written, if it is.
      sig { returns(T.nilable(String)) }
      def file_skip_reason
        if @lines.any? { |line| line.match?(CONTINUED_FROM_LINE) }
          "a FROM line in the file continues before its image reference ends"
        elsif header.any? { |line| line.match?(UNSUPPORTED_HEADER_LINE) }
          "the lines before the first FROM have an escape directive or a continued instruction"
        end
      end

      sig { returns(T::Array[String]) }
      def header
        @lines.take_while { |line| !line.match?(FROM_INSTRUCTION) }
      end

      sig { returns(T::Array[Integer]) }
      def from_lines_with_args
        @lines.each_with_index.filter_map do |line, index|
          index if FROM_REFERENCE.match(line)&.[](:reference)&.include?("$")
        end
      end

      # Why an update to `line` could not be written back, or nil if it can.
      sig do
        params(line: ExpandedLine, candidates: T::Array[ExpandedLine], unexpanded: T::Array[String])
          .returns(T.nilable(String))
      end
      def skip_reason(line, candidates, unexpanded)
        reference = line.reference_text
        # Compare the match rather than anchor the pattern, which would backtrack exponentially (ReDoS).
        return "the parser would not read #{reference} whole" unless reference[@image_spec] == reference

        tag_runs, digest_runs = version_runs(line)
        return "its version or digest comes from more than one place" if tag_runs.length > 1 || digest_runs.length > 1

        own = tag_runs + digest_runs
        if used_elsewhere?(line, own, own.filter_map(&:arg), candidates, unexpanded)
          return "an ARG in its version or digest is also used elsewhere"
        end

        "a pinned digest would break --build-arg changes to its name or tag" if pin_overrides_arg?(line, digest_runs)
      end

      # docker_pin_digests adds a digest to an unpinned image. Docker then ignores the tag, and the digest doesn't
      # exist under another image name, so --build-arg could no longer change either. Empty ARGs count too. An
      # ARG with a `/` after it, as in `${REGISTRY}/node`, is allowed, assuming it selects a mirror with the same
      # digests.
      sig { params(line: ExpandedLine, digest_runs: T::Array[Run]).returns(T::Boolean) }
      def pin_overrides_arg?(line, digest_runs)
        return false unless Dependabot::Experiments.enabled?(:docker_pin_digests) && digest_runs.empty?

        name_range, = components(line.reference_text)
        last_slash = T.must(line.reference_text[name_range]).rindex("/") || -1
        name_start = line.reference.begin + last_slash + 1
        line.runs.any? { |run| run.arg && run.finish >= name_start }
      end

      # Whether an ARG in `args` also feeds text other than the version runs `own`: elsewhere in the
      # line's reference, an image with another reference, or a use that is not expanded.
      sig do
        params(
          line: ExpandedLine,
          own: T::Array[Run],
          args: T::Array[String],
          candidates: T::Array[ExpandedLine],
          unexpanded: T::Array[String]
        ).returns(T::Boolean)
      end
      def used_elsewhere?(line, own, args, candidates, unexpanded)
        return true if args.intersect?(unexpanded)
        return true if (line.runs - own).any? { |run| args.include?(run.arg) }

        candidates.any? do |other|
          !same_reference?(other, line) && other.runs.filter_map(&:arg).intersect?(args)
        end
      end

      # Lines that expand to the same reference with the same ARGs in the same places.
      sig { params(left: ExpandedLine, right: ExpandedLine).returns(T::Boolean) }
      def same_reference?(left, right)
        left.reference_text == right.reference_text && arg_layout(left) == arg_layout(right)
      end

      sig { params(line: ExpandedLine).returns(T::Array[[T.nilable(String), Integer]]) }
      def arg_layout(line)
        line.runs.select(&:arg).map { |run| [run.arg, run.start - line.reference.begin] }
      end

      # The runs holding the version in the tag and the digest: the text a version update rewrites.
      sig { params(line: ExpandedLine).returns([T::Array[Run], T::Array[Run]]) }
      def version_runs(line)
        reference = line.reference_text
        _, tag, digest = components(reference)
        version = version_range(reference, tag)
        tag_runs = runs_in(line, version) | arg_runs_with_optional_v(line, tag.begin...version.begin)
        [tag_runs, runs_in(line, (digest.begin + 1)...digest.end)]
      end

      # A `v` in an ARG without the version can't be removed, since other images may use that ARG too.
      sig { params(line: ExpandedLine, before_version: T::Range[Integer]).returns(T::Array[Run]) }
      def arg_runs_with_optional_v(line, before_version)
        return [] unless line.reference_text[before_version]&.match?(OPTIONAL_V)

        runs_in(line, (before_version.end - 1)...before_version.end).select(&:arg)
      end

      # The update checker only offers tags with the same prefix and suffix (Tag#comparable_to?), so they are not
      # part of the version. The suffix of a sha-suffixed tag is, since its commit hash changes.
      sig { params(reference: String, tag_range: T::Range[Integer]).returns(T::Range[Integer]) }
      def version_range(reference, tag_range)
        return tag_range if tag_range.none?

        tag = Tag.new(T.must(reference[tag_range]).delete_prefix(":"))
        finish = tag_range.end
        finish -= tag.suffix.to_s.length unless tag.format == :sha_suffixed
        first_digit = reference.index(/\d/, tag_range.begin + 1 + tag.prefix.to_s.length)
        first_digit && first_digit < finish ? first_digit...finish : (tag_range.begin + 1)...tag_range.end
      end

      # The runs that wrote the characters in `range` of the reference.
      sig { params(line: ExpandedLine, range: T::Range[Integer]).returns(T::Array[Run]) }
      def runs_in(line, range)
        return [] if range.begin >= range.end

        from = line.reference.begin + range.begin
        to = line.reference.begin + range.end
        line.runs.select { |run| run.start < to && from < run.finish }
      end

      sig { returns(T::Hash[String, Default]) }
      def global_defaults
        defaults = T.let({}, T::Hash[String, Default])
        header.each_with_index do |line, index|
          next unless line.match?(ARG_INSTRUCTION)

          match = ARG_WITH_DEFAULT.match(line)
          if match
            group = T.must(VALUE_GROUPS.find { |name| match[name] })
            defaults[T.must(match[:name])] =
              Default.new(value: T.must(match[group]), line: index, column: match.begin(group))
          elsif !line.match?(ARG_WITHOUT_DEFAULT)
            line.sub(ARG_INSTRUCTION, "").split.each { |word| defaults.delete(T.must(word.split("=", 2).first)) }
          end
        end
        defaults
      end

      # The ARGs that FROM lines and global ARG defaults use outside the references expand_line
      # substitutes: their value reaches an image even where no run records it.
      sig { returns(T::Array[String]) }
      def unexpanded_mentions
        in_header = T.let(true, T::Boolean)
        @lines.flat_map do |line|
          in_header &&= !line.match?(FROM_INSTRUCTION)
          text = if in_header
                   line.match?(ARG_INSTRUCTION) ? line : ""
                 else
                   without_references(line)
                 end
          text.to_enum(:scan, MENTION).map { T.must(T.must(Regexp.last_match)[:name]) }
        end.uniq
      end

      # A FROM line with the references expand_line substitutes taken out, or "" for any other line.
      sig { params(line: String).returns(String) }
      def without_references(line)
        return "" unless line.match?(FROM_INSTRUCTION)

        match = FROM_REFERENCE.match(line)
        return line unless match

        references(match).reverse_each.with_object(line.dup) { |(range, _), text| text[range] = "" }
      end

      sig { params(defaults: T::Hash[String, Default]).returns(T::Hash[Integer, ExpandedLine]) }
      def expand_from_lines(defaults)
        return {} if defaults.empty?

        @lines.each_with_index.filter_map do |line, index|
          match = FROM_REFERENCE.match(line)
          next unless match

          expanded = expand_line(line, index, match, defaults)
          [index, expanded] if expanded.runs.any?(&:arg)
        end.to_h
      end

      sig do
        params(line: String, index: Integer, match: MatchData, defaults: T::Hash[String, Default])
          .returns(ExpandedLine)
      end
      def expand_line(line, index, match, defaults)
        runs = T.let([], T::Array[Run])
        column = 0
        references(match).each do |range, name|
          append(runs, T.must(line[column...range.begin]), index, column, nil)
          default = defaults[name]
          if default
            append(runs, default.value, default.line, default.column, name)
          else
            append(runs, T.must(line[range]), index, range.begin, nil)
          end
          column = range.end
        end
        append(runs, T.must(line[column..]), index, column, nil)
        text = runs.map(&:text).join
        trailing = T.must(line[match.end(:reference)..]).length
        ExpandedLine.new(text: text, runs: runs, reference: match.begin(:reference)...(text.length - trailing))
      end

      # Each ARG reference in the image reference of a FROM line: where it is in the line, and its name.
      sig { params(match: MatchData).returns(T::Array[[T::Range[Integer], String]]) }
      def references(match)
        start = match.begin(:reference)
        T.must(match[:reference]).to_enum(:scan, REFERENCE).map do
          found = T.must(Regexp.last_match)
          [(start + found.begin(0))...(start + found.end(0)), T.must(found[:braced] || found[:bare])]
        end
      end

      sig do
        params(runs: T::Array[Run], text: String, line: Integer, column: Integer, arg: T.nilable(String)).void
      end
      def append(runs, text, line, column, arg)
        runs << Run.new(text: text, start: runs.last&.finish || 0, line: line, column: column, arg: arg)
      end

      sig { params(expanded: ExpandedLine, new_line: String).returns(T::Array[Edit]) }
      def edits_for(expanded, new_line)
        old_reference = expanded.reference_text
        new_reference = updated_reference(expanded, new_line)
        old_parts = components(old_reference)
        new_parts = components(new_reference)
        raise conflict_error(expanded) if old_reference[old_parts[0]] != new_reference[new_parts[0]]

        version_runs(expanded).each_with_index.flat_map do |runs, index|
          old_range = T.must(old_parts[index + 1])
          old_text = T.must(old_reference[old_range])
          new_text = T.must(new_reference[T.must(new_parts[index + 1])])
          next [] if old_text == new_text

          component_edits(expanded, expanded.reference.begin + old_range.begin, old_text, new_text, runs.first)
        end
      end

      # The image reference in `new_line`, which may differ from the expanded line only there.
      sig { params(expanded: ExpandedLine, new_line: String).returns(String) }
      def updated_reference(expanded, new_line)
        start = expanded.reference.begin
        reference = T.must(new_line[start..])[/\A\S*/].to_s
        rest = expanded.text[expanded.reference.end..]
        raise conflict_error(expanded) unless new_line == "#{expanded.text[0...start]}#{reference}#{rest}"

        reference
      end

      # A missing tag or digest is an empty range where it would be.
      sig { params(reference: String).returns(Components) }
      def components(reference)
        at = reference.index("@") || reference.length
        name_and_tag = T.must(reference[0...at])
        colon = name_and_tag.rindex(":")
        tag_start = colon && colon > (name_and_tag.rindex("/") || -1) ? colon : at
        [0...tag_start, tag_start...at, at...reference.length]
      end

      # The edits that turn `old_text` at `offset` into `new_text`. Only text skip_reason checked may change:
      # the version run and an optional `v` before it or, for a digest added where there was none, the text after
      # the reference, which is the line's last run. The parts of `old_text` written elsewhere must be the same in
      # `new_text`.
      sig do
        params(
          expanded: ExpandedLine, offset: Integer, old_text: String, new_text: String, version_run: T.nilable(Run)
        ).returns(T::Array[Edit])
      end
      def component_edits(expanded, offset, old_text, new_text, version_run)
        run = version_run || T.must(expanded.runs.last)
        from = [run.start, offset].max
        to = [run.finish, offset + old_text.length].min
        before = T.must(old_text[0...(from - offset)])
        after = T.must(old_text[(to - offset)..])
        drops_v = before.match?(OPTIONAL_V) && !new_text.start_with?(before)
        before = before.chop if drops_v
        replacement = text_between(new_text, before, after)
        raise conflict_error(expanded) unless replacement

        edits = T.let([[[run.line, run.column + from - run.start, to - from], replacement]], T::Array[Edit])
        edits << [character_key(expanded, from - 1), ""] if drops_v
        edits
      end

      sig { params(text: String, before: String, after: String).returns(T.nilable(String)) }
      def text_between(text, before, after)
        text[/\A#{Regexp.escape(before)}(.*)#{Regexp.escape(after)}\z/, 1]
      end

      # Where the character at `index` in the expanded line is written.
      sig { params(expanded: ExpandedLine, index: Integer).returns(EditKey) }
      def character_key(expanded, index)
        run = T.must(expanded.runs.find { |candidate| candidate.start <= index && index < candidate.finish })
        [run.line, run.column + index - run.start, 1]
      end

      sig { params(lines: T::Array[String], edits: T::Hash[EditKey, String]).returns(String) }
      def apply(lines, edits)
        edits.group_by { |(line, _, _), _| line }.each do |index, line_edits|
          text = T.must(lines[index]).dup
          line_edits.sort_by { |(_, column, _), _| -column }.each do |(_, column, length), replacement|
            text[column, length] = replacement
          end
          lines[index] = text
        end
        lines.join
      end

      sig { params(expanded: ExpandedLine).returns(RuntimeError) }
      def conflict_error(expanded)
        RuntimeError.new(
          "Cannot write the update to #{expanded.reference_text} back to the Dockerfile: it would change " \
          "text written in more than one ARG or line, or change one ARG two ways. Dependabot should have " \
          "skipped this image; please report the Dockerfile in an issue"
        )
      end
    end
  end
end
