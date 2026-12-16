# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/dependency"

module Dependabot
  module UpdateCheckers
    NpmDependencyUpdate = T.type_alias do
      {
        dependency: Dependabot::Dependency,
        version: T.nilable(T.any(String, Gem::Version)),
        previous_version: T.nilable(T.any(String, Gem::Version))
      }
    end
  end
end
