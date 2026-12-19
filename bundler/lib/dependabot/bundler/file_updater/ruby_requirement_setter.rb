# typed: strict
# frozen_string_literal: true

require "parser"
require "prism"
require "sorbet-runtime"

require "dependabot/bundler/file_updater"
require "dependabot/bundler/requirement"
require "dependabot/bundler/version"

module Dependabot
  module Bundler
    class FileUpdater
      class RubyRequirementSetter
        extend T::Sig

        RUBY_VERSIONS = %w(
          1.8.7 1.9.3 2.0.0 2.1.10 2.2.10 2.3.8 2.4.10 2.5.9 2.6.10 2.7.8 3.0.7 3.1.7 3.2.11 3.3.13 3.4.12 4.0.9
        ).freeze

        LANGUAGE = "ruby"

        sig { returns(Dependabot::DependencyFile) }
        attr_reader :gemspec

        sig { params(gemspec: Dependabot::DependencyFile).void }
        def initialize(gemspec:)
          @gemspec = gemspec
        end

        sig { params(content: String).returns(String) }
        def rewrite(content)
          requirement = ruby_requirement
          return content unless requirement

          buffer = Parser::Source::Buffer.new("(gemfile_content)")
          buffer.source = content
          ast = Prism::Translation::ParserCurrent.new.parse(buffer)

          version = ruby_version(requirement)
          if find_declaration(ast, :ruby)
            GemfileRewriter.new(ruby_version: version).rewrite(buffer, ast)
          else
            "ruby '#{version}'\n" + content
          end
        end

        private

        sig { params(requirement: Gem::Requirement).returns(Dependabot::Version) }
        def ruby_version(requirement)
          ruby_version =
            RUBY_VERSIONS
            .map { |v| Dependabot::Bundler::Version.new(v) }.sort
            .find { |v| requirement.satisfied_by?(v) }

          unless ruby_version
            raise ToolVersionNotSupported.new(
              LANGUAGE,
              requirement.to_s,
              RUBY_VERSIONS.join(", ")
            )
          end

          ruby_version
        end

        sig { returns(T.nilable(Gem::Requirement)) }
        def ruby_requirement
          ast = Prism::Translation::ParserCurrent.parse(gemspec.content)
          requirement_node = find_declaration(ast, :required_ruby_version=)
          return unless requirement_node

          expression = DeclarationArguments.expression(DeclarationArguments.first(requirement_node))
          value = begin
            eval(expression.source) # rubocop:disable Security/Eval
          rescue StandardError
            return nil
          end

          parse_requirement(value)
        end

        sig { params(value: Object).returns(T.nilable(Gem::Requirement)) }
        def parse_requirement(value)
          case value
          when nil, Gem::Requirement then value
          when String then Dependabot::Bundler::Requirement.new(value)
          when Array
            requirements = value.each_with_index.map do |item, index|
              raise TypeError, "required_ruby_version[#{index}] must be a string" unless item.is_a?(String)

              item
            end
            Dependabot::Bundler::Requirement.new(requirements)
          else
            raise TypeError, "Expected a string, string array or Gem::Requirement for required_ruby_version"
          end
        end

        sig do
          params(node: T.nilable(Parser::AST::Node), selector: Symbol).returns(T.nilable(Parser::AST::Node))
        end
        def find_declaration(node, selector)
          return unless node
          return node if node.children[1] == selector && (selector == :required_ruby_version= || node.type == :send)

          node.children.each do |child|
            next unless child.is_a?(Parser::AST::Node)

            declaration = find_declaration(child, selector)
            return declaration if declaration
          end
          nil
        end

        class GemfileRewriter < Parser::TreeRewriter
          extend T::Sig

          sig { override.params(ruby_version: Dependabot::Version).void }
          def initialize(ruby_version:)
            @ruby_version = ruby_version
          end

          sig { override.params(node: Parser::AST::Node).void }
          def on_send(node)
            return unless node.type == :send && node.children[1] == :ruby

            argument = DeclarationArguments.first(node)
            replace(DeclarationArguments.expression(argument), "'#{ruby_version}'")
          end

          private

          sig { returns(Dependabot::Version) }
          attr_reader :ruby_version
        end
      end
    end
  end
end
