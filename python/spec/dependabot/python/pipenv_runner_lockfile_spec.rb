# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/python/pipenv_runner"
require "dependabot/python/language_version_manager"

RSpec.describe Dependabot::Python::PipenvRunner do
  extend T::Sig

  sig { params(content: String).returns(Dependabot::Python::PipenvRunner) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  def runner_with_lockfile(content)
    dependency = Dependabot::Dependency.new(
      name: "demo", version: "3.0", previous_version: "2.0", requirements: [], package_manager: "pip"
    )
    described_class.new(
      dependency: dependency,
      lockfile: Dependabot::DependencyFile.new(name: "Pipfile.lock", content: content),
      language_version_manager: instance_double(Dependabot::Python::LanguageVersionManager, python_major_minor: "3.11")
    )
  end

  before do
    allow(Dependabot::SharedHelpers).to receive(:run_shell_command).and_return("")
    allow(File).to receive(:read).and_call_original
  end

  it "rejects invalid extras before running Pipenv" do
    upgrade = runner_with_lockfile('{"default":{"demo":{"version":"==2.0","extras":[42]}}}')

    expect { upgrade.run_upgrade("==3.0") }.to raise_error(TypeError, /default.*extras must contain only strings/)
    expect(Dependabot::SharedHelpers).not_to have_received(:run_shell_command)
  end

  it "identifies a malformed version in the updated lockfile" do
    upgrade = runner_with_lockfile('{"develop":{"demo":{"version":"==2.0"}}}')
    allow(File).to receive(:read).with("Pipfile.lock").and_return('{"develop":{"demo":{"version":42}}}')

    expect { upgrade.run_upgrade_and_fetch_version("==3.0") }
      .to raise_error(TypeError, /develop.*version must be a string/)
  end

  it "uses the original matching group for both extras and the updated version" do
    upgrade = runner_with_lockfile(<<~JSON)
      {"default":{"demo":{"version":"==1.0","extras":42}},"develop":{"demo":{"version":"===2.0","extras":["test"]}}}
    JSON
    updated = '{"default":{"demo":{"version":"==2.0"}},"develop":{"demo":{"version":"==3.0"}}}'
    allow(File).to receive(:read).with("Pipfile.lock").and_return(updated)

    expect(upgrade.run_upgrade_and_fetch_version("==3.0")).to eq("3.0")
    expect(Dependabot::SharedHelpers).to have_received(:run_shell_command)
      .with("pyenv exec pipenv upgrade --verbose demo[test]==3.0 --dev", any_args)
  end
end
