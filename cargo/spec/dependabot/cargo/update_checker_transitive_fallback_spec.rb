# typed: true
# frozen_string_literal: true

require "spec_helper"

# The Cargo image includes the updater, but its grouping rules are not on the gem's load path.
$LOAD_PATH << File.expand_path("../dependabot-updater/lib", common_dir)

require "dependabot/cargo/update_checker"
require "dependabot/cargo/file_parser"
require "dependabot/cargo/file_updater"
require "dependabot/dependency_file"
require "dependabot/job"
require "dependabot/updater/semver_grouping_rules"
require_relative "../../support/crates_index"

RSpec.describe Dependabot::Cargo::UpdateChecker do
  describe "transitive fallback updates with an offline Cargo registry" do
    let(:dependency_files) do
      files = %w(Cargo.toml Cargo.lock).map { |name| Dependabot::DependencyFile.new(name: name, content: File.read(name)) }
      config = ".cargo/config.toml"
      if File.file?(config)
        files << Dependabot::DependencyFile.new(name: config, content: File.read(config), support_file: true)
      end
      files
    end
    let(:dependency) do
      Dependabot::Cargo::FileParser.new(dependency_files: dependency_files, source: nil)
                                   .parse.find { |entry| entry.name == "widget" }
    end
    let(:cargo_commands) { [] }
    let(:cargo_env) { { "CARGO_HOME" => File.expand_path("home"), "CARGO_NET_OFFLINE" => "true" } }

    around do |example|
      manifest = fixture("manifests", "transitive_fallback")
      Dependabot::SharedHelpers.in_a_temporary_directory do
        File.write("Cargo.toml", manifest)
        example.run
      end
    end

    def fresh_checker(ignored: nil, update_cooldown: nil, raise_on_ignored: false)
      ignored_versions = ignored ? ["= #{ignored}"] : []
      described_class.new(
        dependency:, dependency_files:, credentials: [], ignored_versions:, update_cooldown:, raise_on_ignored:
      )
    end

    def registry_dependency(name, requirement, optional: false, features: [])
      { name: name, req: requirement, features: features, optional: optional, default_features: true, kind: "normal" }
    end

    def publish_crate(
      name,
      version,
      deps: [],
      features: {},
      links: nil,
      yanked: false,
      pubtime: "2024-01-01T00:00:00Z",
      registry: "registry"
    )
      path = "#{registry}/index#{URI(CratesIndex.url(name)).path}"
      FileUtils.mkdir_p(File.dirname(path))
      # Cargo resolves these dependencies from registry metadata alone,
      # so the fixture needs neither crate archives nor real checksums.
      record = { name:, vers: version, deps:, features:, links:, pubtime:, cksum: "0" * 64, yanked: }
      File.open(path, "a") { |index| index.puts(record.to_json) }
    end

    def lock_widget(version, requirement:)
      publish_crate("parent", "1.0.0", deps: [registry_dependency("widget", requirement)])
      publish_crate("widget", version)
      system(cargo_env, "cargo", "generate-lockfile", exception: true)
    end

    def configure_alternate_registry
      index = "sparse+https://registry.example.com/index/"
      FileUtils.mkdir_p(".cargo")
      File.write(".cargo/config.toml", <<~TOML)
        [registries.alt]
        index = "#{index}"
      TOML
      File.open("home/config.toml", "a") { |file| file.puts(<<~TOML) }
        [source.alt]
        registry = "#{index}"
        replace-with = "alternate"
        [source.alternate]
        local-registry = "#{Dir.pwd}/alternate"
      TOML
      stub_request(:get, "https://registry.example.com/index/config.json").to_return(
        body: { dl: "https://registry.example.com/api/v1/crates", api: "https://registry.example.com" }.to_json
      )
    end

    def precise_selections
      cargo_commands.filter_map { |command| command[/--precise (\S+)/, 1] }
    end

    before do
      # Configure the offline registry through CARGO_HOME so the project itself
      # does not declare a source replacement, which would disable fallback selection.
      FileUtils.mkdir_p(%w(home src))
      File.write("home/config.toml", <<~TOML)
        [source.crates-io]
        replace-with = "fixture"
        [source.fixture]
        local-registry = "#{Dir.pwd}/registry"
      TOML
      FileUtils.touch("src/lib.rs")

      # The manifest already depends on helper 1 and linker 1.
      # Enabling helper 1's "need" feature pulls in linker 2, which conflicts
      # with linker 1 because both link the same native library.
      publish_crate("linker", "1.0.0", links: "native")
      publish_crate("linker", "2.0.0", links: "native")
      publish_crate("withdrawn", "1.0.0", yanked: true)
      publish_crate(
        "helper",
        "1.0.0",
        deps: [
          registry_dependency("linker", "^2", optional: true),
          registry_dependency("withdrawn", "^1", optional: true)
        ],
        features: { need: ["linker"] }
      )

      # helper 2 and cycle 1 form an indirect dependency cycle.
      publish_crate("helper", "2.0.0", deps: [registry_dependency("cycle", "^1")])
      publish_crate("cycle", "1.0.0", deps: [registry_dependency("helper", "^2")])

      # Serve Dependabot the same registry metadata Cargo reads from disk,
      # including releases published during the example.
      crates_index_url = CratesIndex.url("widget")
      index = File.expand_path("registry/index#{URI(crates_index_url).path}")
      stub_request(:get, crates_index_url).to_return { { body: File.read(index) } }

      # Record the commands but run real Cargo against the offline registry.
      allow(Open3).to receive(:capture2e).and_wrap_original do |original, options, command|
        cargo_commands << command
        original.call(options.merge(cargo_env), command)
      end
    end

    it "writes the verified patch without changing a direct alias or the same crate from another registry" do
      configure_alternate_registry
      # The key matches the transitive crate, but the requirement belongs to other.
      File.open("Cargo.toml", "a") do |file|
        file.puts('widget = { package = "other", version = "2" }', 'second = { version = "1", registry = "alt" }')
      end
      publish_crate("other", "1.0.1")
      publish_crate("other", "2.0.0")
      publish_crate("second", "1.0.0", registry: "alternate", deps: [registry_dependency("widget", "^1")])
      publish_crate("widget", "1.5.0", registry: "alternate")

      # Start with widget 1.0.0 locked, then publish six upgrades that satisfy parent's requirement:
      # - 1.0.6 is still within cooldown.
      # - 1.0.5 is ignored by policy.
      # - 1.0.4 enables a feature requiring a yanked release.
      # - 1.0.3 enables a feature that introduces a native library conflict.
      # - 1.0.2 introduces an indirect dependency cycle.
      # - 1.0.1 is the newest permitted version Cargo can resolve.
      lock_widget("1.0.0", requirement: "^1")
      publish_crate("widget", "1.0.1")
      publish_crate("widget", "1.0.2", deps: [registry_dependency("helper", "^2")])
      publish_crate("widget", "1.0.3", deps: [registry_dependency("helper", "^1", features: ["need"])])
      publish_crate("widget", "1.0.4", deps: [registry_dependency("helper", "^1", features: ["withdrawn"])])
      publish_crate("widget", "1.0.5")
      publish_crate("widget", "1.0.6", pubtime: Time.now.utc.iso8601)
      # Keep the preflight maximum above Cargo's selection so it cannot mask an excluded update.
      publish_crate("widget", "2.0.0")

      cooldown = Dependabot::Package::ReleaseCooldownOptions.new(default_days: 7)
      checker = fresh_checker(ignored: "1.0.5", update_cooldown: cooldown, raise_on_ignored: true)
      expect(checker.latest_version.to_s).to eq("2.0.0")
      updates = checker.updated_dependencies(requirements_to_unlock: :own)
      expect(updates).to contain_exactly(having_attributes(previous_version: "1.0.0", version: "1.0.1"))
      expect(precise_selections).to eq(%w(1.0.4 1.0.3 1.0.2 1.0.1))

      updater = Dependabot::Cargo::FileUpdater.new(
        dependencies: updates, dependency_files: dependency_files, credentials: []
      )
      changed_files = updater.updated_dependency_files
      expect(changed_files.map(&:name)).to eq(["Cargo.lock"])
      content = T.must(changed_files.fetch(0).content)

      # Reapply the same version against the original manifest. If the temporary
      # manifest pinned the alias, Cargo would need to repair the lockfile and --locked would fail.
      File.write("Cargo.lock", content)
      system(cargo_env, "cargo", "update", "--locked", "-p", "widget:1.0.1", "--precise", "1.0.1", exception: true)

      packages = TomlRB.parse(content).fetch("package")
      expect(packages).to include(
        hash_including("name" => "other", "version" => "2.0.0"),
        hash_including("name" => "parent", "dependencies" => ["widget 1.0.1"]),
        hash_including("name" => "second", "dependencies" => ["widget 1.5.0"])
      )
      expect(packages.select { |package| package["name"] == "widget" }).to contain_exactly(
        hash_including("version" => "1.0.1", "source" => "registry+https://github.com/rust-lang/crates.io-index"),
        hash_including("version" => "1.5.0", "source" => "sparse+https://registry.example.com/index/")
      )
    end

    # Cover the possible combinations of eligible maximum and fallback
    # update types for stable, 0.y.z and 0.0.z releases.
    context "when grouping verified fallbacks" do
      let(:rules) do
        job = instance_double(Dependabot::Job, package_manager: "cargo")
        Dependabot::Updater::SemverGroupingRules.new(job: job)
      end
      let(:group) { Dependabot::DependencyGroup.new(name: "patches", rules: { "update-types" => ["patch"] }) }

      # Exercise all eight combinations of permitted update types,
      # including groups accepting every type or none.
      let(:update_type_combinations) do
        types = %w(major minor patch)
        (0..types.size).flat_map { |size| types.combination(size).to_a }
      end

      def expect_optimized_fallback_grouping(locked:, fallback:, ignored:, eligible_maximum:)
        # The parent caps Cargo's selection at the ignored release, even if a higher release exists.
        lock_widget(locked, requirement: ">= #{locked}, <= #{ignored}")
        [fallback, ignored, eligible_maximum].uniq.each { |version| publish_crate("widget", version) }

        # Resolve unconditionally with Cargo to establish the expected
        # group membership independently of the grouping optimization.
        reference = fresh_checker(ignored:)
        expect(reference.latest_version.to_s).to eq(eligible_maximum)
        update = reference.updated_dependencies(requirements_to_unlock: :own).fetch(0)
        expect(update.version).to eq(fallback)
        expect(precise_selections).to eq([fallback])

        resolved_type = Dependabot::Cargo::Version.update_type(locked, update.version)
        maximum_type = Dependabot::Cargo::Version.update_type(locked, eligible_maximum)

        # A patch maximum permits only patches; a stable 0.0.x permits only breaking upgrades.
        update_type_is_fixed = maximum_type == "patch" || locked.match?(/\A0\.0\.\d+\z/)

        update_type_combinations.each do |accepted|
          expect_group_membership(accepted, resolved_type, ignored, update_type_is_fixed:)
        end
      end

      def expect_group_membership(accepted, resolved_type, ignored, update_type_is_fixed:)
        group = Dependabot::DependencyGroup.new(name: "test", rules: { "update-types" => accepted })
        # A fresh checker cannot reuse the reference resolution or another group's result.
        commands_before = cargo_commands.size
        allowed = rules.allow_grouping?(group, dependency, fresh_checker(ignored:)) { :own }
        expect(allowed).to eq(accepted.include?(resolved_type)), "group: #{accepted}, resolved type: #{resolved_type}"

        return unless update_type_is_fixed || accepted.empty? || accepted == %w(major minor patch)

        expect(cargo_commands.size).to eq(commands_before)
      end

      it "rejects a minor update without running Cargo when only an older release is ignored" do
        lock_widget("2.0.119", requirement: "^2")
        publish_crate("widget", "2.0.118")
        publish_crate("widget", "2.1.0")

        allowed = rules.allow_grouping?(group, dependency, fresh_checker(ignored: "2.0.118")) { :own }
        expect(allowed).to be(false)
        expect(cargo_commands).to be_empty
      end

      context "with cooldown but no ignores" do
        let(:cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 3) }
        let(:checker) { fresh_checker(update_cooldown: cooldown) }

        it "rejects a minor update without running Cargo when only an older release is cooling down" do
          lock_widget("2.0.119", requirement: "^2")
          publish_crate("widget", "2.0.118", pubtime: Time.now.utc.iso8601)
          publish_crate("widget", "2.1.0")

          allowed = rules.allow_grouping?(group, dependency, checker) { raise "Unexpected unlock calculation" }
          expect(allowed).to be(false)
          expect(cargo_commands).to be_empty
          expect(a_request(:get, CratesIndex.url("widget"))).to have_been_made.once
        end

        it "groups a patch fallback when a compatible minor release is cooling down" do
          lock_widget("2.0.119", requirement: "<= 2.1.0")
          publish_crate("widget", "2.0.120")
          publish_crate("widget", "2.1.0", pubtime: Time.now.utc.iso8601)
          publish_crate("widget", "2.2.0")

          # Two checkers can share the same dependency but apply different cooldowns.
          expect(checker.latest_version.to_s).to eq("2.2.0")
          expect(rules.allow_grouping?(group, dependency, fresh_checker) { :own }).to be(false)
          expect(cargo_commands).to be_empty

          expect(rules.allow_grouping?(group, dependency, checker) { :own }).to be(true)
          expect(precise_selections).to eq(["2.0.120"])
        end
      end

      it "matches a stable patch maximum" do
        expect_optimized_fallback_grouping(
          locked: "1.0.0", fallback: "1.0.1", ignored: "1.0.2", eligible_maximum: "1.0.1"
        )
      end

      it "matches a stable minor maximum with a patch fallback" do
        expect_optimized_fallback_grouping(
          locked: "1.0.0", fallback: "1.0.1", ignored: "1.0.2", eligible_maximum: "1.1.0"
        )
      end

      it "matches a stable minor maximum with a minor fallback" do
        expect_optimized_fallback_grouping(
          locked: "1.0.0", fallback: "1.1.0", ignored: "1.1.1", eligible_maximum: "1.1.0"
        )
      end

      it "matches a stable major maximum with a patch fallback" do
        expect_optimized_fallback_grouping(
          locked: "1.0.0", fallback: "1.0.1", ignored: "1.0.2", eligible_maximum: "2.0.0"
        )
      end

      it "matches a stable major maximum with a minor fallback" do
        expect_optimized_fallback_grouping(
          locked: "1.0.0", fallback: "1.1.0", ignored: "1.1.1", eligible_maximum: "2.0.0"
        )
      end

      it "matches a stable major maximum with a major fallback" do
        expect_optimized_fallback_grouping(
          locked: "1.0.0", fallback: "2.0.0", ignored: "2.0.1", eligible_maximum: "2.0.0"
        )
      end

      it "matches a pre-1.0 patch maximum" do
        expect_optimized_fallback_grouping(
          locked: "0.2.0", fallback: "0.2.1", ignored: "0.2.2", eligible_maximum: "0.2.1"
        )
      end

      it "matches a pre-1.0 major maximum with a patch fallback" do
        expect_optimized_fallback_grouping(
          locked: "0.2.0", fallback: "0.2.1", ignored: "0.2.2", eligible_maximum: "0.3.0"
        )
      end

      it "matches a pre-1.0 major maximum with a major fallback" do
        expect_optimized_fallback_grouping(
          locked: "0.2.0", fallback: "0.3.0", ignored: "0.3.1", eligible_maximum: "0.3.0"
        )
      end

      it "matches a breaking 0.0.x update" do
        expect_optimized_fallback_grouping(
          locked: "0.0.1", fallback: "0.0.2", ignored: "0.0.3", eligible_maximum: "0.0.2"
        )
      end

      it "matches a 0.0.x prerelease with a stable patch fallback" do
        expect_optimized_fallback_grouping(
          locked: "0.0.1-rc.1", fallback: "0.0.1", ignored: "0.0.2", eligible_maximum: "0.0.3"
        )
      end
    end
  end
end
