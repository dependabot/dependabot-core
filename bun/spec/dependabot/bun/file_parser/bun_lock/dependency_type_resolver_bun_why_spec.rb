# typed: strict
# frozen_string_literal: true

require "fileutils"
require "open3"
require "tmpdir"
require "spec_helper"
require "dependabot/bun/file_parser/bun_lock"
require "dependabot/bun/file_parser/bun_lock/dependency_type_resolver"

# Checks the resolver against Bun's own answer, so a Bun upgrade that changes how
# packages are keyed or linked shows up here. `bun why` prints every path to a
# package and starts a path with "dev" when it begins at a devDependencies entry.
RSpec.describe Dependabot::Bun::FileParser::BunLock::DependencyTypeResolver do
  extend T::Sig

  sig { returns(String) }
  let(:project_dir) { Dir.mktmpdir }

  before do
    skip "bun is not installed" unless system("bun", "--version", out: File::NULL, err: File::NULL)
  end

  after { FileUtils.remove_entry(project_dir) }

  # Returns { "name@version" => true } for packages bun why reports as development only.
  sig { params(dir: String).returns(T::Hash[String, T::Boolean]) }
  def bun_why_development(dir)
    output, status = Open3.capture2e("bun", "why", "*", chdir: dir)
    output = output.force_encoding(Encoding::UTF_8)
    raise "bun why failed: #{output}" unless status.success?

    output.split(/\n{2,}/).each_with_object({}) do |block, result|
      header, *lines = block.lines.map(&:chomp)
      next if header.nil? || lines.any? { |line| line.include?("No dependents found") }

      name, _, version = header.rpartition("@")
      # Skips workspace entries such as "app@workspace:packages/app".
      next if name.empty? || !version.match?(/\A\d/)

      result["#{name}@#{version}"] = path_starts(lines).all? { |text| text.start_with?("dev ") }
    end
  end

  # The last line of each printed path, which names the workspace the path starts from.
  sig { params(lines: T::Array[String]).returns(T::Array[String]) }
  def path_starts(lines)
    nodes = lines.filter_map do |line|
      marker = line.index("─ ")
      [marker, line[(marker + 2)..]] if marker
    end

    nodes.each_with_index.filter_map do |(depth, text), index|
      following = nodes[index + 1]
      text if following.nil? || following.first <= depth
    end
  end

  sig { returns(T::Hash[String, T::Boolean]) }
  def resolver_development
    content = File.read(File.join(project_dir, "bun.lock"))
    lockfile = Dependabot::Bun::FileParser::BunLock.new(
      Dependabot::DependencyFile.new(name: "bun.lock", content: content)
    )
    records = T.must(lockfile.records)
    production_by_key = described_class.new(workspaces: lockfile.workspaces, records: records).production_by_key

    records.each_with_object({}) do |(key, record), result|
      next unless record.version

      # bun why reports each name@version once, across every copy (such as "app/ms" and
      # "debug/ms"), so it is development only when every copy is.
      label = "#{record.name}@#{record.version}"
      result[label] = result.fetch(label, true) && !production_by_key.fetch(key, true)
    end
  end

  sig { params(fixture_name: String).void }
  def expect_agreement_with_bun_why(fixture_name)
    fixture_dir = File.expand_path("../../../../fixtures/projects/bun/#{fixture_name}", __dir__)
    FileUtils.cp_r("#{fixture_dir}/.", project_dir)
    expected = bun_why_development(project_dir)

    expect(expected).not_to be_empty
    expect(resolver_development.select { |label, _| expected.key?(label) }).to eq(expected)
  end

  it "agrees with bun why for the simple_v1 fixture" do
    expect_agreement_with_bun_why("simple_v1")
  end

  it "agrees with bun why for the grapher_with_subdeps fixture" do
    expect_agreement_with_bun_why("grapher_with_subdeps")
  end

  it "agrees with bun why for the wildcard fixture" do
    expect_agreement_with_bun_why("wildcard")
  end

  it "agrees with bun why for the workspace_dependency_types fixture" do
    expect_agreement_with_bun_why("workspace_dependency_types")
  end

  it "agrees with bun why for the direct_dev_transitive_production fixture" do
    expect_agreement_with_bun_why("direct_dev_transitive_production")
  end

  it "agrees with bun why for the direct_dev_unrelated_production_copy fixture" do
    expect_agreement_with_bun_why("direct_dev_unrelated_production_copy")
  end

  it "agrees with bun why for the multi_manifest_dev_dependency fixture" do
    expect_agreement_with_bun_why("multi_manifest_dev_dependency")
  end
end
