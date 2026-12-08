# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/bazel/file_parser"

module Dependabot
  module Bazel
    class FileParser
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
        end

        sig { returns(T::Array[FunctionCall]) }
        def parse_function_calls
          function_calls = T.let([], T::Array[FunctionCall])

          while @position < @length
            skip_whitespace_and_comments

            next unless @position < @length
            next if @resolve_variables && parse_assignment?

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

          unless name && current_char == "="
            @position = start_position
            @line = start_line
            return false
          end

          move_to_next_char
          value = parse_value
          @variables[name] = value unless value.nil?
          true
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

        sig { void }
        def skip_whitespace_and_comments
          while @position < @length
            case current_char
            when /\s/
              move_to_next_char
            when "#"
              move_to_next_char while current_char && current_char != "\n"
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
          return nil if value.nil?

          { param_name => value }
        end

        sig { returns(T.nilable(Object)) }
        def parse_value
          value = parse_primary_value
          skip_whitespace_and_comments

          while current_char == "+"
            move_to_next_char
            additional_value = parse_primary_value
            value = concatenate_values(value, additional_value)
            skip_whitespace_and_comments
          end

          value
        end

        sig { params(left: T.nilable(Object), right: T.nilable(Object)).returns(T.nilable(Object)) }
        def concatenate_values(left, right)
          return left + right if left.is_a?(Array) && right.is_a?(Array)
          return left + right if left.is_a?(String) && right.is_a?(String)

          Dependabot.logger.warn("Unable to statically resolve Starlark concatenation on line #{@line}")
          nil
        end

        sig { returns(T.nilable(Object)) }
        def parse_primary_value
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
            value = parse_unknown_value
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

            skip_whitespace_and_comments
            if current_char == "("
              @position = start_position
              @line = start_line
              return try_parse_function_call
            end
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

          while current_char && current_char != quote_char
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

        sig { returns(T.nilable(String)) }
        def parse_unknown_value
          value = T.let("", String)
          depth = 0

          while current_char && @position < @length
            char = current_char

            case char
            when "(", "[", "{"
              depth += 1
            when ")", "]", "}"
              break unless depth.positive?

              depth -= 1
            when ","
              break if depth.zero?

            end
            value += T.must(char)

            move_to_next_char
          end

          value.strip.empty? ? nil : value.strip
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
