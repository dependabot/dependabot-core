# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

extend T::Sig # rubocop:disable Style/MixinUsage

sig { returns(String) }
def common_dir
  @common_dir ||= T.let(Gem::Specification.find_by_name("dependabot-common").gem_dir, T.nilable(String))
end

sig { params(path: String).returns(T::Boolean) }
def require_common_spec(path)
  require "#{common_dir}/spec/dependabot/#{path}"
end

require "#{common_dir}/spec/spec_helper.rb"

# turbo_tests splits spec files by size, so one worker can finish more than ten minutes before the slowest one.
SimpleCov.merge_timeout(3600)

sig do
  params(
    name: String,
    version: T.nilable(String),
    required_version: T.nilable(Dependabot::DependencyRequirement::Requirement),
    previous_required_version: T.nilable(Dependabot::DependencyRequirement::Requirement),
    file: String,
    source: T.nilable(Dependabot::DependencyRequirement::Source)
  ).returns(Dependabot::Dependency)
end
def create_dependency(
  name:,
  version:,
  required_version:,
  previous_required_version:,
  file: "package.json",
  source: nil
)
  Dependabot::Dependency.new(
    name: name,
    version: version,
    package_manager: "npm_and_yarn",
    requirements: [{
      file: file,
      requirement: required_version,
      groups: ["dependencies"],
      source: source
    }],
    previous_requirements: [{
      file: file,
      requirement: previous_required_version,
      groups: ["dependencies"],
      source: source
    }]
  )
end

# Runtime and package-manager selection use thread-local job state. Clear active selections after each example
# so one repository cannot decide which Node, npm, or pnpm a later spec runs.
RSpec.configure do |config|
  config.after do
    Thread.current[:npm_and_yarn_dependency_files] = nil
    Thread.current[:npm_and_yarn_credentials] = nil
    Thread.current[:npm_and_yarn_node_version_manager] = nil
    Thread.current[:npm_and_yarn_npm_version_selector] = nil
    Thread.current[:npm_and_yarn_npm_version_selectors] = nil
  end
end
