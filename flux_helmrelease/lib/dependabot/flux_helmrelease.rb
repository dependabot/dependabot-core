# typed: strong
# frozen_string_literal: true

# These all need to be required so the various classes can be registered in a
# lookup table of package manager names to concrete classes.
require "dependabot/flux_helmrelease/file_fetcher"
require "dependabot/flux_helmrelease/file_parser"
require "dependabot/flux_helmrelease/update_checker"
require "dependabot/flux_helmrelease/file_updater"
require "dependabot/flux_helmrelease/metadata_finder"
require "dependabot/flux_helmrelease/version"
require "dependabot/flux_helmrelease/requirement"

require "dependabot/pull_request_creator/labeler"
Dependabot::PullRequestCreator::Labeler
  .register_label_details("flux_helmrelease", name: "flux", colour: "5468FF")

require "dependabot/dependency"
Dependabot::Dependency.register_production_check("flux_helmrelease", ->(_) { true })
