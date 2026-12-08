# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/bazel/file_parser"

module Dependabot
  module Bazel
    class FileParser
      class ExpressionScanner
        extend T::Sig

        sig { params(stop_at_newline: T::Boolean).void }
        def initialize(stop_at_newline:)
          @stop_at_newline = stop_at_newline
          @depth = T.let(0, Integer)
          @quote_char = T.let(nil, T.nilable(String))
          @escaped = T.let(false, T::Boolean)
          @comment = T.let(false, T::Boolean)
        end

        sig { params(char: String).returns(T::Boolean) }
        def boundary?(char)
          return true if @stop_at_newline && @depth.zero? && char == "\n"
          return false unless @depth.zero?

          [",", ")", "]", "}"].include?(char)
        end

        sig { params(char: String).void }
        def consume(char)
          if @comment
            @comment = false if char == "\n"
          elsif @quote_char
            consume_quoted_character(char)
          else
            consume_unquoted_character(char)
          end
        end

        private

        sig { params(char: String).void }
        def consume_quoted_character(char)
          if @escaped
            @escaped = false
          elsif char == "\\"
            @escaped = true
          elsif char == @quote_char
            @quote_char = nil
          end
        end

        sig { params(char: String).void }
        def consume_unquoted_character(char)
          case char
          when '"', "'"
            @quote_char = char
          when "(", "[", "{"
            @depth += 1
          when ")", "]", "}"
            @depth -= 1 if @depth.positive?
          when "#"
            @comment = true
          end
        end
      end

      class StarlarkParser
        extend T::Sig

        class FunctionCall < T::Struct
          const :name, String
          const :arguments, T::Hash[String, Object]
          const :positional_arguments, T::Array[Object]
          const :line, Integer
        end

        sig { params(content: String, resolve_variables: T::Boolean).void }
        def initialize(content, resolve_variables: false)
          @content = content
          @position = T.let(0, Integer)
          @line = T.let(1, Integer)
          @length = T.let(content.length, Integer)
          @resolve_variables = resolve_variables
          @variables = T.let({}, T::Hash[String, Object])
          @pending_function_calls = T.let([], T::Array[FunctionCall])
        end

        sig { returns(T::Array[FunctionCall]) }
        def parse_function_calls
          function_calls = T.let([], T::Array[FunctionCall])

          while @position < @length
            skip_whitespace_and_comments

            next unless @position < @length

            if @resolve_variables && parse_assignment?
              function_calls.concat(@pending_function_calls)
              @pending_function_calls.clear
              next
            end

            start_position = @position
            function_call = try_parse_function_call
            function_calls << function_call if function_call

            move_to_next_char if @position == start_position
          end

          function_calls
        end

        private

        sig { returns(T::Boolean) }
        def parse_assignment?
          start_position = @position
          start_line = @line
          name = parse_identifier
          skip_whitespace_and_comments

          augmented = current_char == "+" && peek_char == "="
          assignment = current_char == "=" && peek_char != "="
          unless name && (assignment || augmented)
            @position = start_position
            @line = start_line
            return false
          end

          move_to_next_char if augmented
          move_to_next_char

          value = parse_value(stop_at_newline: true)
          store_assignment(name, value, augmented: augmented)
          @pending_function_calls << value if value.is_a?(FunctionCall)
          true
        end

        sig { params(name: String, value: T.nilable(Object), augmented: T::Boolean).void }
        def store_assignment(name, value, augmented:)
          if augmented
            combined_value = concatenate_values(@variables[name], value, allow_strings: true)
            if combined_value
              @variables[name] = combined_value
              return
            end

            @variables.delete(name)
            Dependabot.logger.warn("Unable to resolve augmented Starlark assignment for #{name} on line #{@line}")
          elsif value.nil?
            @variables.delete(name)
          else
            @variables[name] = value
          end
        end

        sig { returns(T.nilable(String)) }
        def current_char
          return nil if @position >= @length

          @content[@position]
        end

        sig { params(offset: Integer).returns(T.nilable(String)) }
        def peek_char(offset = 1)
          peek_pos = @position + offset
          return nil if peek_pos >= @length

          @content[peek_pos]
        end

        sig { void }
        def move_to_next_char
          @line += 1 if current_char == "\n"
          @position += 1
        end

        sig { params(stop_at_newline: T::Boolean).void }
        def skip_whitespace_and_comments(stop_at_newline: false)
          while @position < @length
            case current_char
            when /\s/
              break if stop_at_newline && current_char == "\n"

              move_to_next_char
            when "#"
              move_to_next_char while current_char && current_char != "\n"
              break if stop_at_newline

              move_to_next_char if current_char == "\n"
            else
              break
            end
          end
        end

        sig { returns(T.nilable(FunctionCall)) }
        def try_parse_function_call
          start_line = @line

          function_name = parse_identifier
          return nil unless function_name

          skip_whitespace_and_comments

          return nil unless current_char == "("

          move_to_next_char

          keyword_arguments, positional_arguments = parse_function_arguments

          skip_whitespace_and_comments
          return nil unless current_char == ")"

          move_to_next_char

          FunctionCall.new(
            name: function_name,
            arguments: keyword_arguments,
            positional_arguments: positional_arguments,
            line: start_line
          )
        rescue StandardError
          move_to_next_char while current_char && current_char != "\n"
          move_to_next_char if current_char == "\n"
          nil
        end

        sig { returns(T.nilable(String)) }
        def parse_identifier
          return nil unless current_char&.match?(/[a-zA-Z_]/)

          identifier = T.let("", String)
          while current_char&.match?(/[a-zA-Z0-9_]/)
            char = current_char
            identifier += char if char
            move_to_next_char
          end

          identifier.empty? ? nil : identifier
        end

        sig { returns([T::Hash[String, Object], T::Array[Object]]) }
        def parse_function_arguments
          keyword_arguments = T.let({}, T::Hash[String, Object])
          positional_arguments = T.let([], T::Array[Object])

          skip_whitespace_and_comments

          return [keyword_arguments, positional_arguments] if current_char == ")"

          loop do
            skip_whitespace_and_comments
            break if current_char == ")"

            if (keyword_arg = parse_keyword_argument)
              keyword_arguments.merge!(keyword_arg)
            else
              positional_value = parse_value
              positional_arguments << positional_value if positional_value
            end

            skip_whitespace_and_comments

            break if current_char == ")"

            break unless current_char == ","

            move_to_next_char
            skip_whitespace_and_comments
          end

          [keyword_arguments, positional_arguments]
        end

        sig { returns(T.nilable(T::Hash[String, Object])) }
        def parse_keyword_argument
          start_pos = @position
          start_line = @line

          param_name = parse_identifier
          return nil unless param_name

          skip_whitespace_and_comments

          unless current_char == "="
            @position = start_pos
            @line = start_line
            return nil
          end

          move_to_next_char
          skip_whitespace_and_comments

          value = parse_value
          return {} if value.nil?

          { param_name => value }
        end

        sig { params(stop_at_newline: T::Boolean).returns(T.nilable(Object)) }
        def parse_value(stop_at_newline: false)
          value = parse_primary_value(stop_at_newline: stop_at_newline)
          skip_whitespace_and_comments(stop_at_newline: stop_at_newline)

          while current_char == "+"
            move_to_next_char
            additional_value = parse_primary_value(stop_at_newline: stop_at_newline)
            value = concatenate_values(value, additional_value, allow_strings: @resolve_variables)
            skip_whitespace_and_comments(stop_at_newline: stop_at_newline)
          end

          unsupported_suffix = current_char &&
                               (!stop_at_newline || current_char != "\n") &&
                               ![",", ")", "]", "}"].include?(current_char)
          if unsupported_suffix
            parse_unknown_value(stop_at_newline: stop_at_newline)
            Dependabot.logger.warn("Unable to statically resolve Starlark expression on line #{@line}")
            return nil
          end

          value
        end

        sig do
          params(
            left: T.nilable(Object),
            right: T.nilable(Object),
            allow_strings: T::Boolean
          ).returns(T.nilable(Object))
        end
        def concatenate_values(left, right, allow_strings: false)
          return left + right if left.is_a?(Array) && right.is_a?(Array)
          return left + right if allow_strings && left.is_a?(String) && right.is_a?(String)

          Dependabot.logger.warn("Unable to statically resolve Starlark concatenation on line #{@line}")
          nil
        end

        sig { params(stop_at_newline: T::Boolean).returns(T.nilable(Object)) }
        def parse_primary_value(stop_at_newline: false)
          skip_whitespace_and_comments

          case current_char
          when '"', "'"
            parse_string
          when /[0-9]/
            parse_number
          when "["
            parse_array
          when /[a-zA-Z_]/
            parse_identifier_value
          else
            value = parse_unknown_value(stop_at_newline: stop_at_newline)
            return value unless @resolve_variables && value

            Dependabot.logger.warn("Unable to statically resolve Starlark expression on line #{@line}")
            nil
          end
        end

        sig { returns(T.nilable(Object)) }
        def parse_identifier_value
          start_position = @position
          start_line = @line
          identifier = parse_identifier

          case identifier
          when "True" then true
          when "False" then false
          when "None" then nil
          else
            return identifier unless @resolve_variables && identifier

            identifier_end = @position
            identifier_end_line = @line
            skip_whitespace_and_comments
            if current_char == "("
              @position = start_position
              @line = start_line
              return try_parse_function_call
            end
            @position = identifier_end
            @line = identifier_end_line
            return @variables[identifier] if @variables.key?(identifier)

            Dependabot.logger.warn("Unable to resolve Starlark variable #{identifier} on line #{@line}")
            nil
          end
        end

        sig { returns(T.nilable(String)) }
        def parse_string
          quote_char = current_char
          return nil unless quote_char == '"' || quote_char == "'"

          move_to_next_char
          string_value = T.let("", String)

          while current_char && current_char != quote_char && current_char != "\n"
            if current_char == "\\"
              string_value += parse_escape_sequence
            elsif current_char
              string_value += T.must(current_char)
            end
            move_to_next_char
          end

          move_to_next_char if current_char == quote_char
          string_value
        end

        sig { returns(String) }
        def parse_escape_sequence
          move_to_next_char
          case current_char
          when "n"
            "\n"
          when "t"
            "\t"
          when "r"
            "\r"
          when "\\"
            "\\"
          when '"'
            '"'
          when "'"
            "'"
          else
            current_char.to_s
          end
        end

        sig { returns(T.nilable(T.any(Integer, Float))) }
        def parse_number
          number_str = T.let("", String)

          while current_char&.match?(/[0-9.]/)
            char = current_char
            number_str += char if char
            move_to_next_char
          end

          return nil if number_str.empty?

          number_str.include?(".") ? number_str.to_f : number_str.to_i
        end

        sig { returns(T.nilable(T::Array[Object])) }
        def parse_array
          return nil unless current_char == "["

          move_to_next_char

          array_items = T.let([], T::Array[Object])

          skip_whitespace_and_comments

          loop do
            skip_whitespace_and_comments
            break if current_char == "]"

            value = parse_value
            array_items << value if value

            skip_whitespace_and_comments

            break if current_char == "]"

            break unless current_char == ","

            move_to_next_char
            skip_whitespace_and_comments
          end

          move_to_next_char if current_char == "]"
          array_items
        end

        sig { params(stop_at_newline: T::Boolean).returns(T.nilable(String)) }
        def parse_unknown_value(stop_at_newline: false)
          scanner = ExpressionScanner.new(stop_at_newline: stop_at_newline)
          value = T.let("", String)

          while (char = current_char)
            break if scanner.boundary?(char)

            value += char
            scanner.consume(char)
            move_to_next_char
          end

          value = value.strip
          value.empty? ? nil : value
        end

        sig { void }
        def skip_to_next_argument
          depth = 0

          while current_char && @position < @length
            case current_char
            when "(", "[", "{"
              depth += 1
            when ")", "]", "}"
              break unless depth.positive?

              depth -= 1
            when ","
              break if depth.zero?

            end
            move_to_next_char
          end
        end
      end
    end
  end
end
