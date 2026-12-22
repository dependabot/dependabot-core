# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/package/npm_package_json"

RSpec.describe Dependabot::Package::NpmPackageJson do
  it "keeps local paths in section order and extracts scoped names from resolution globs" do
    file = Dependabot::DependencyFile.new(name: "package.json", content: <<~JSON)
      {
        "dependencies": {"demo": "file:../demo", "registered": "link:react"},
        "devDependencies": {"demo": "./dev"},
        "optionalDependencies": {"archive": "file:../archive.tgz"},
        "resolutions": {"**/@org/pkg": "link:./pkg", "parent/**/child": "../child"}
      }
    JSON

    expect(described_class.from_file(file).path_dependencies).to eq(
      [
        ["demo", "file:../demo"], ["demo", "./dev"], ["archive", "file:../archive.tgz"],
        ["@org/pkg", "link:./pkg"], ["child", "../child"]
      ]
    )
  end
end
