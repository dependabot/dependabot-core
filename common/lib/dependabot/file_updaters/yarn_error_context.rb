# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/dependency"
require "dependabot/dependency_file"

module Dependabot
  module FileUpdaters
    YarnErrorContext = T.type_alias do
      {
        dependencies: T::Array[Dependabot::Dependency],
        dependency_files: T::Array[Dependabot::DependencyFile],
        yarn_lock: Dependabot::DependencyFile
      }
    end
  end
end
