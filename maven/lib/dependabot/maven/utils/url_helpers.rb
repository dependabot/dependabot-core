# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Dependabot
  module Maven
    module Utils
      module UrlHelpers
        extend T::Sig

        sig { params(url: String).returns(String) }
        def self.strip_trailing_slashes(url)
          url.dup.tap { |value| value.delete_suffix!("/") while value.end_with?("/") }
        end
      end
    end
  end
end
