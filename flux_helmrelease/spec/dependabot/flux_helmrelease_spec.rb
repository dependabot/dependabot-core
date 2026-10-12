# typed: strong
# frozen_string_literal: true

require "spec_helper"
require "dependabot/flux_helmrelease"
require_common_spec "shared_examples_for_autoloading"

RSpec.describe Dependabot::FluxHelmrelease do
  it_behaves_like "it registers the required classes", "flux_helmrelease"
end
