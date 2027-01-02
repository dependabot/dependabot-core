# typed: strict
# frozen_string_literal: true

RSpec.shared_context "with a Cargo dependency locked at multiple versions" do
  let(:dependency) do
    attributes = { name: "syn", requirements: [], package_manager: "cargo" }
    locked = %w(1.0.109 3.0.9).map do |version|
      Dependabot::Dependency.new(**attributes, version: version)
    end
    Dependabot::Dependency.new(**attributes, version: "1.0.109", metadata: { all_versions: locked })
  end
  let(:update_rules) do
    { "ignore-conditions" => [{ "dependency-name" => "*", "update-types" => ["version-update:semver-patch"] }] }
  end
  let(:job_definition) do
    job_definition_fixture("bundler/version_updates/pull_request_simple").tap do |definition|
      definition["job"].merge!("package-manager" => "cargo", "allowed-updates" => [{ "dependency-type" => "all" }])
      definition["job"].merge!(update_rules)
    end
  end
  let(:patch_ranges) do
    { "1.0.109" => ["> 1.0.109, < 1.1"], "3.0.9" => ["> 3.0.9, < 3.1"] }
  end

  before do
    allow(Dependabot::Utils).to receive(:version_class_for_package_manager).with("cargo").and_return(Dependabot::Version)
    allow(Dependabot::Utils).to receive(:requirement_class_for_package_manager)
      .with("cargo").and_return(Dependabot::Requirement)
  end
end
