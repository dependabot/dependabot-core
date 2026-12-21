# typed: strict
# frozen_string_literal: true

require "parser"
require "sorbet-runtime"
require "dependabot/bundler/file_updater"

module Dependabot
  module Bundler
    class FileUpdater
      module DeclarationArguments
        extend T::Sig

        # A send node starts with the receiver and method name.
        sig { params(node: Parser::AST::Node).returns(Parser::AST::Node) }
        def self.first(node)
          argument = node.children[2]
          raise TypeError, "Missing argument for #{node.children[1]}" unless argument.is_a?(Parser::AST::Node)

          argument
        end

        sig { params(node: Parser::AST::Node).returns(T::Array[Parser::AST::Node]) }
        def self.remaining(node)
          node.children.drop(3).map do |argument|
            raise TypeError, "Invalid argument for #{node.children[1]}" unless argument.is_a?(Parser::AST::Node)

            argument
          end
        end

        sig { params(node: Parser::AST::Node).returns(Parser::Source::Range) }
        def self.expression(node)
          range = node.loc&.expression
          raise TypeError, "Missing declaration source range" unless range.is_a?(Parser::Source::Range)

          range
        end
      end
    end
  end
end
