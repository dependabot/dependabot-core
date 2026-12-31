# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/npm_and_yarn/file_updater/package_json_updater"

RSpec.describe Dependabot::NpmAndYarn::FileUpdater::PackageJsonUpdater do
  extend T::Sig

  sig { params(content: String, names: T::Array[String]).returns(T.nilable(String)) }
  def update_overrides(content, names = ["demo"])
    file = Dependabot::DependencyFile.new(name: "package.json", content: content)
    dependencies = names.map do |name|
      Dependabot::Dependency.new(
        name: name,
        package_manager: "npm_and_yarn",
        previous_version: "1.0.0",
        version: "1.1.0",
        requirements: [],
        previous_requirements: []
      )
    end
    described_class.new(package_json: file, dependencies: dependencies).updated_package_json.content
  end

  it "selects resolutions before filtering out nested entries" do
    content = '{"resolutions":{"demo":{"child":"1.0.0"}},"overrides":{"demo":"1.0.0"}}'

    expect(update_overrides(content)).to eq(content)
  end

  it "keeps an empty resolutions section ahead of overrides" do
    content = '{"resolutions":{},"overrides":{"demo":"1.0.0"}}'

    expect(update_overrides(content)).to eq(content)
  end

  it "updates both entries without reading unused pnpm settings or changing formatting" do
    content = '{"resolutions":false,"overrides":{"demo":"^1.0.0", "other":"~1.0.0"},"pnpm":42}'

    expect(update_overrides(content, %w(demo other))).to eq(content.gsub("1.0.0", "1.1.0"))
  end

  it "reports the selected malformed field without including its value" do
    expect { update_overrides('{"pnpm":{"overrides":42}}') }
      .to raise_error(TypeError, "/package.json: pnpm.overrides must be an object")
  end
end
