# typed: strong
# frozen_string_literal: true

require "dependabot/dependency_file"
require "dependabot/python/file_parser/pipfile_document"
require "dependabot/python/file_updater"
require "sorbet-runtime"

module Dependabot
  module Python
    class FileUpdater < Dependabot::FileUpdaters::Base
      class PipfilePreparer
        extend T::Sig

        sig { params(pipfile: Dependabot::DependencyFile).void }
        def initialize(pipfile:)
          @document = T.let(FileParser::PipfileDocument.from_file(pipfile), FileParser::PipfileDocument)
        end

        sig { params(credentials: T::Array[Dependabot::Credential]).returns(String) }
        def replace_sources(credentials)
          @document.with_sources(credentials)
        end

        sig { params(requirement: String).returns(String) }
        def update_python_requirement(requirement)
          @document.with_python_requirement(requirement)
        end

        sig { params(original: Dependabot::DependencyFile).returns(String) }
        def update_ssl_requirement(original)
          @document.with_source_ssl(FileParser::PipfileDocument.from_file(original))
        end
      end
    end
  end
end
