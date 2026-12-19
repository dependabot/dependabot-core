# typed: strict
# frozen_string_literal: true

require "native_spec_helper"
require "shared_contexts"
require "timeout"

RSpec.describe BundlerDefinitionRubyVersionPatch do
  extend T::Sig

  include_context "when in a temporary bundler directory"
  include_context "when stubbing rubygems compact index"

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(String) }
  let(:project_name) { "ruby_version_implied" }
  sig { returns(T.any(Bundler::UI::Shell, Bundler::UI::Silent)) }
  let(:ui) { Bundler.ui }
  # rubocop:enable RSpec/ScatteredLet

  before do
    Bundler.ui = Bundler::UI::Silent.new
  end

  after { Bundler.ui = ui }

  it "updates to the most recent version" do
    in_tmp_folder do
      File.delete(".ruby-version")
      definition = Bundler::Definition.build("Gemfile", "Gemfile.lock", gems: ["statesman"])
      definition.resolve_remotely!
      specs = definition.resolve["statesman"]
      expect(specs.size).to eq(1)
      spec = specs.first
      expect(spec.version).to eq("7.2.0")
    end
  end

  it "doesn't update to a version that is not compatible with the Ruby version implied by .ruby-version" do
    in_tmp_folder do
      definition = Bundler::Definition.build("Gemfile", "Gemfile.lock", gems: ["statesman"])
      definition.resolve_remotely!
      specs = definition.resolve["statesman"]
      expect(specs.size).to eq(1)
      spec = specs.first
      expect(spec.version).to eq("2.0.1")
    end
  end

  context "when a gem requires an older Ruby than the updater runs" do
    sig { returns(T::Array[Gem::Version]) }
    subject(:resolved_versions) do
      in_tmp_folder do
        definition = Bundler::Definition.build("Gemfile", "Gemfile.lock", gems: ["statesman"])
        Timeout.timeout(5) { definition.resolve_remotely! }
        definition.resolve["statesman"].map(&:version)
      end
    end

    before do
      allow(Bundler).to receive(:user_cache).and_return(tmp_path.join(".bundle-cache"))
      stub_request(:get, "https://index.rubygems.org/info/statesman").to_return(status: 200, body: <<~INDEX)
        ---
        2.0.1 |ruby:>= 3.4&< 4.0,rubygems:>= 0
        7.2.0 |ruby:>= 3.4&< 4.0,rubygems:>= 0
      INDEX
    end

    it "resolves with the version from .ruby-version" do
      File.write(tmp_path.join(".ruby-version"), "3.4.9\n")

      expect(resolved_versions).to eq([Gem::Version.new("7.2.0")])
    end

    it "resolves with a compatible Ruby within the Gemfile range" do
      File.open(tmp_path.join("Gemfile"), "a") { |file| file.puts('ruby ">= 3.3", "< 4.0"') }

      expect(resolved_versions).to eq([Gem::Version.new("7.2.0")])
    end
  end
end
