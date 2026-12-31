# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/julia/update_checker"

RSpec.describe Dependabot::Julia::UpdateChecker, "#custom_registries" do
  extend T::Sig

  sig { params(options: T::Hash[Symbol, Object]).returns(T::Array[T::Hash[Symbol, String]]) }
  def registries(options)
    dep = Dependabot::Dependency.new(name: "Example", version: "1.0.0", package_manager: "julia", requirements: [])
    described_class.new(dependency: dep, dependency_files: [], credentials: [], options: options).custom_registries
  end

  it "reports the invalid field and index without exposing the value" do
    expect { registries(registries: { julia: [{}, { "url" => 42 }] }) }
      .to raise_error(TypeError, "registries.julia[1].url must be a string")
  end

  it "normalizes string and symbol keys without dropping entries or reordering them" do
    url = "https://example.org/Registry.git"
    entries = [{ "url" => url, type: "git" }, {}, { url: url }]

    expect(registries(registries: { julia: entries })).to eq([{ url: url, type: "git" }, {}, { url: url }])
  end

  it "uses the default registry when Julia has no configuration" do
    expect(registries({})).to be_empty
    expect(registries(registries: { julia: nil })).to be_empty
  end

  it "rejects malformed containers before version lookup" do
    expect { registries(registries: []) }.to raise_error(TypeError, "registries must be a hash")
    expect { registries(registries: { julia: {} }) }.to raise_error(TypeError, "registries.julia must be an array")
    expect { registries(registries: { julia: [false] }) }
      .to raise_error(TypeError, "registries.julia[0] must be a hash")
  end
end
