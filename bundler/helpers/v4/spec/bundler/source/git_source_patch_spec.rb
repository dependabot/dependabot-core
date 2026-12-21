# typed: strict
# frozen_string_literal: true

require "native_spec_helper"

RSpec.describe Bundler::Source::Git do
  describe "#serialize_gemspecs_in" do
    it "restores the load path when evaluating a gemspec raises" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "broken.gemspec"), 'raise "broken gemspec"')
        source = described_class.new("uri" => "https://github.com/dependabot/broken")
        load_path = $LOAD_PATH.dup

        expect { source.send(:serialize_gemspecs_in, Pathname.new(dir)) }.to raise_error(Bundler::GemspecError)
        expect($LOAD_PATH).to eq(load_path)
      end
    end
  end
end
