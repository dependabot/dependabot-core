# typed: false
# Sorbet cannot resolve contexts and fixtures generated inside shared examples. https://srb.help/7003
# frozen_string_literal: true

RSpec.shared_examples "a pip resolver reading pyproject constraints" do
  let(:dependency_files) { [requirements_file, pyproject, python_version_file] }
  let(:requirements_file) { Dependabot::DependencyFile.new(name: "constraints.txt", content: "django==1.2.4\n") }
  let(:dependency_requirements) do
    [{ file: "constraints.txt", requirement: "==1.2.4", groups: [], source: nil }]
  end
  let(:pyproject) { Dependabot::DependencyFile.new(name: "pyproject.toml", content: pyproject_content) }
  let(:pyproject_content) do
    <<~TOML
      [project]
      dependencies = [
        "requests[security]==2.31.0; python_version >= '3.10'",
        "django==1.2.4",
        false,
        123,
      ]
      [tool.pip]
      constraints = ["constraints.txt", false, 123]
    TOML
  end
  let(:security_advisories) do
    [
      Dependabot::SecurityAdvisory.new(
        dependency_name: dependency_name,
        package_manager: dependency.package_manager,
        vulnerable_versions: ["<= 2.1.0"]
      )
    ]
  end

  before do
    language_manager = instance_double(Dependabot::Python::LanguageVersionManager, python_version: "3.11.0")
    allow(Dependabot::Python::LanguageVersionManager).to receive(:new).and_return(language_manager)
    registry_finder = instance_double(
      Dependabot::Python::Package::PackageRegistryFinder, registry_urls: ["https://pypi.org/simple/"]
    )
    allow(Dependabot::Python::Package::PackageRegistryFinder).to receive(:new).and_return(registry_finder)
    stub_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/")
      .to_return(status: 200, body: { info: { requires_dist: ["django (<2)"] } }.to_json)
  end

  it "uses string dependency and constraint entries to block incompatible updates" do
    expect(resolver.latest_resolvable_version).to be_nil
    expect(resolver.lowest_resolvable_security_fix_version).to be_nil
  end

  it "reuses the parsed document between public resolver calls" do
    expect(resolver.latest_resolvable_version).to be_nil
    pyproject.content = "[project]\ndependencies = []\n"
    expect(resolver.lowest_resolvable_security_fix_version).to be_nil
  end

  context "with a scalar constraint path" do
    let(:pyproject_content) { super().sub('["constraints.txt", false, 123]', '"constraints.txt"') }

    it "retains the same compatibility guard" do
      expect(resolver.latest_resolvable_version).to be_nil
    end
  end

  context "with an excluded Python marker" do
    let(:pyproject_content) { super().sub("python_version >= '3.10'", "python_version < '3.0'") }

    it "does not use the excluded pin" do
      expect(resolver.latest_resolvable_version).to eq(Gem::Version.new("3.2.4"))
    end
  end

  context "with optional constraints-file peers" do
    let(:pyproject_content) { "" }
    let(:requirements_file) do
      Dependabot::DependencyFile.new(name: "constraints.txt", content: "requests==2.31.0\ndjango==1.2.4\n")
    end
    let(:other_resolver) do
      described_class.new(
        dependency: dependency,
        dependency_files: dependency_files,
        credentials: credentials,
        ignored_versions: ignored_versions,
        security_advisories: security_advisories
      )
    end

    before do
      stub_request(:get, "https://pypi.org/pypi/django/json").to_return(status: 404)
      %w(3.2.4 2.1.1).each do |version|
        stub_request(:get, "https://pypi.org/pypi/django/#{version}/json/")
          .to_return(status: 200, body: { info: { requires_dist: [] } }.to_json)
      end
    end

    [503, 404].each do |status|
      context "when peer metadata returns #{status}" do
        before do
          stub_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/").to_return(status: status)
        end

        it "does not block normal or security updates" do
          expect(resolver.latest_resolvable_version).to eq(Gem::Version.new("3.2.4"))
          expect(resolver.lowest_resolvable_security_fix_version).to eq(Gem::Version.new("2.1.1"))
        end
      end
    end

    it "warns and skips malformed peer metadata" do
      stub_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/")
        .to_return(status: 200, body: "{invalid")
      allow(Dependabot.logger).to receive(:warn).and_call_original
      expect(Dependabot.logger).to receive(:warn).with(/requests.*2\.31\.0/).at_least(:once)

      expect(resolver.lowest_resolvable_security_fix_version).to eq(Gem::Version.new("2.1.1"))
    end

    it "does not poison subsequent release lookups after an optional metadata timeout" do
      stub_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/").to_timeout

      expect(resolver.lowest_resolvable_security_fix_version).to eq(Gem::Version.new("2.1.1"))
      expect(other_resolver.latest_resolvable_version).to eq(Gem::Version.new("3.2.4"))
    end

    context "when optional metadata repeatedly times out on the same host" do
      let(:requirements_file) do
        pins = Array.new(150) { |i| "peer-#{i}==1.0" }
        Dependabot::DependencyFile.new(name: "constraints.txt", content: (pins << "django==1.2.4").join("\n"))
      end

      it "bounds peer requests across resolvers without letting an unchecked update through" do
        peer_metadata = stub_request(:get, %r{https://pypi.org/pypi/peer-\d+/1\.0/json/}).to_timeout

        expect(resolver.latest_resolvable_version).to be_nil
        expect(other_resolver.lowest_resolvable_security_fix_version).to be_nil
        expect(Dependabot::RegistryClient.get(url: pypi_url).status).to eq(200)
        expect(peer_metadata).to have_been_requested.times(3)
      end
    end

    it "shares successful metadata across resolver instances" do
      expect(resolver.latest_resolvable_version).to be_nil
      expect(other_resolver.latest_resolvable_version).to be_nil
      expect(a_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/")).to have_been_made.once
    end

    it "caches unsupported endpoints without converting them into metadata failures" do
      stub_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/").to_return(status: 404)

      expect(resolver.latest_resolvable_version).to eq(Gem::Version.new("3.2.4"))
      expect(other_resolver.latest_resolvable_version).to eq(Gem::Version.new("3.2.4"))
      expect(a_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/")).to have_been_made.once
    end

    it "retries transient failures in another resolver" do
      stub_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/")
        .to_return({ status: 503 }, { status: 200, body: { info: { requires_dist: ["django<2"] } }.to_json })

      expect(resolver.latest_resolvable_version).to eq(Gem::Version.new("3.2.4"))
      expect(other_resolver.latest_resolvable_version).to be_nil
      expect(a_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/")).to have_been_made.twice
    end

    it "does not reuse metadata across credential scopes" do
      stub_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/")
        .to_return(
          { status: 200, body: { info: { requires_dist: ["django<2"] } }.to_json },
          { status: 200, body: { info: { requires_dist: [] } }.to_json }
        )
      isolated_resolver = described_class.new(
        dependency: dependency,
        dependency_files: dependency_files,
        credentials: [],
        ignored_versions: ignored_versions,
        security_advisories: security_advisories
      )

      expect(resolver.latest_resolvable_version).to be_nil
      expect(isolated_resolver.latest_resolvable_version).to eq(Gem::Version.new("3.2.4"))
      expect(a_request(:get, "https://pypi.org/pypi/requests/2.31.0/json/")).to have_been_made.twice
    end

    it "does not reuse metadata from another registry" do
      version_finder = instance_double(
        Dependabot::Python::UpdateChecker::LatestVersionFinder,
        latest_version: Dependabot::Python::Version.new("3.2.4")
      )
      allow(Dependabot::Python::UpdateChecker::LatestVersionFinder).to receive(:new).and_return(version_finder)
      registry_finder = instance_double(Dependabot::Python::Package::PackageRegistryFinder)
      allow(Dependabot::Python::Package::PackageRegistryFinder).to receive(:new).and_return(registry_finder)
      allow(registry_finder).to receive(:registry_urls)
        .and_return(["https://pypi.org/simple/"], ["https://other.example/simple/"])
      stub_request(:get, "https://other.example/pypi/requests/2.31.0/json/")
        .to_return(status: 200, body: { info: { requires_dist: [] } }.to_json)
      stub_request(:get, "https://other.example/pypi/django/3.2.4/json/")
        .to_return(status: 200, body: { info: { requires_dist: [] } }.to_json)

      expect(resolver.latest_resolvable_version).to be_nil
      expect(other_resolver.latest_resolvable_version).to eq(Gem::Version.new("3.2.4"))
    end

    it "bounds metadata requests to two per package for 150 independently checked pins" do
      names = Array.new(150) { |i| "package-#{i}" }
      files = [Dependabot::DependencyFile.new(
        name: "constraints.txt", content: names.map { |name| "#{name}==1.0\n" }.join
      )]
      version_finder = instance_double(
        Dependabot::Python::UpdateChecker::LatestVersionFinder,
        latest_version: Dependabot::Python::Version.new("2.0")
      )
      allow(Dependabot::Python::UpdateChecker::LatestVersionFinder).to receive(:new).and_return(version_finder)
      metadata_url = %r{https://pypi.org/pypi/package-\d+/(?:1|2)\.0/json/}
      stub_request(:get, metadata_url).to_return(status: 200, body: { info: { requires_dist: [] } }.to_json)

      names.each do |name|
        peer = Dependabot::Dependency.new(
          name: name,
          version: "1.0",
          requirements: [{ file: "constraints.txt", requirement: "==1.0", groups: [], source: nil }],
          package_manager: dependency.package_manager
        )
        peer_resolver = described_class.new(
          dependency: peer,
          dependency_files: files,
          credentials: credentials,
          ignored_versions: [],
          security_advisories: []
        )
        expect(peer_resolver.latest_resolvable_version).to eq(Gem::Version.new("2.0"))
      end

      expect(a_request(:get, metadata_url)).to have_been_made.times(300)
    end
  end

  ["project = false", "[project]\ndependencies = false"].each do |content|
    context "with a malformed project container #{content.inspect}" do
      let(:pyproject_content) { content }

      it "retains the empty dependency fallback" do
        expect(resolver.latest_resolvable_version).to eq(Gem::Version.new("3.2.4"))
      end
    end
  end

  {
    "missing content" => nil,
    "invalid TOML" => "[invalid",
    "duplicate keys" => "[project]\ndependencies = []\ndependencies = []"
  }.each do |description, content|
    context "with #{description}" do
      let(:pyproject_content) { content }

      it "caches the existing empty-document fallback" do
        expect(resolver.latest_resolvable_version).to eq(Gem::Version.new("3.2.4"))
        pyproject.content = "[project]\ndependencies = [\"requests==2.31.0\"]\n"
        expect(resolver.lowest_resolvable_security_fix_version).to eq(Gem::Version.new("2.1.1"))
      end
    end
  end
end

RSpec.shared_examples "a pip checker updating coupled constraints" do |package_manager|
  let(:dependency_files) do
    [Dependabot::DependencyFile.new(
      name: "constraints.txt",
      content: "pydantic==2.13.5\npydantic-core==2.46.5\n"
    )]
  end
  let(:coupled_dependencies) do
    { "pydantic" => "2.13.5", "pydantic-core" => "2.46.5" }.map do |name, version|
      Dependabot::Dependency.new(
        name: name,
        version: version,
        requirements: [{ file: "constraints.txt", requirement: "==#{version}", groups: [], source: nil }],
        package_manager: package_manager
      )
    end
  end
  let(:group) do
    Dependabot::DependencyGroup.new(name: "pydantic", rules: { "patterns" => ["pydantic*"] }).tap do |group|
      group.dependencies.concat(coupled_dependencies)
    end
  end
  let(:grouped_dependencies) { group&.dependencies || [] }
  let(:grouped_ignored_versions) { {} }
  let(:grouped_security_advisories) { {} }
  let(:coupled_security_advisories) { [] }
  let(:checker) do
    described_class.new(
      dependency: coupled_dependencies.fetch(lead_index),
      dependency_files: dependency_files,
      credentials: [],
      dependency_group: group,
      security_advisories: coupled_security_advisories,
      options: {
        grouped_dependencies: grouped_dependencies,
        grouped_dependency_ignored_versions: grouped_ignored_versions,
        grouped_dependency_security_advisories: grouped_security_advisories
      }
    )
  end

  let(:lead_index) { 0 }
  let(:available_pydantic_versions) { ["2.14.4"] }
  let(:available_core_versions) { ["2.50.5"] }

  before do
    %w(pydantic pydantic-core).each do |name|
      versions = name == "pydantic-core" ? available_core_versions : available_pydantic_versions
      stub_request(:get, "https://pypi.org/pypi/#{name}/json").to_return(
        status: 200,
        body: {
          releases: versions.to_h do |release_version|
            [release_version, [{
              filename: "#{name.tr('-', '_')}-#{release_version}.tar.gz",
              url: "https://files.pythonhosted.org/#{name}-#{release_version}.tar.gz",
              yanked: false
            }]]
          end
        }.to_json
      )
      stub_request(:get, "https://pypi.org/simple/#{name}/")
        .to_return(
          status: 200,
          body: versions.map do |release_version|
            "<a href=\"#{name.tr('-', '_')}-#{release_version}.tar.gz\">#{name} #{release_version}</a>"
          end.join
        )
    end
    {
      "pydantic/2.13.5" => ["pydantic-core==2.46.5"],
      "pydantic/2.13.6" => ["pydantic-core==2.46.6"],
      "pydantic/2.14.4" => ["pydantic-core==2.50.5"],
      "pydantic-core/2.46.5" => [],
      "pydantic-core/2.46.6" => [],
      "pydantic-core/2.50.5" => [],
      "pydantic-core/2.51.0" => []
    }.each do |path, requirements|
      stub_request(:get, "https://pypi.org/pypi/#{path}/json/")
        .to_return(status: 200, body: { info: { requires_dist: requirements } }.to_json)
    end
  end

  if package_manager == "uv"
    it "does not unlock multiple constraints pins together" do
      expect(checker.latest_version.to_s).to eq("2.14.4")
      expect(checker.updated_dependencies(requirements_to_unlock: :all)).to be_empty
    end

    next
  end

  [0, 1].each do |index|
    context "when checking #{index.zero? ? 'pydantic' : 'pydantic-core'} first" do
      let(:lead_index) { index }

      it "updates the coupled pins atomically rather than unlocking one pin" do
        expect(checker.latest_version.to_s).to eq(index.zero? ? "2.14.4" : "2.50.5")
        expect(checker.can_update?(requirements_to_unlock: :own)).to be(false)
        expect(checker.can_update?(requirements_to_unlock: :all)).to be(true)
        updates = checker.updated_dependencies(requirements_to_unlock: :all)

        expect(updates.to_h { |dep| [dep.name, dep.version] })
          .to eq("pydantic" => "2.14.4", "pydantic-core" => "2.50.5")
        updater = Dependabot::FileUpdaters.for_package_manager(package_manager).new(
          dependencies: updates, dependency_files: dependency_files, credentials: []
        )
        expect(updater.updated_dependency_files.first.content)
          .to eq("pydantic==2.14.4\npydantic-core==2.50.5\n")
      end
    end
  end

  context "without a configured group" do
    let(:group) { nil }

    it "keeps the incompatible individual update blocked" do
      expect(checker.can_update?(requirements_to_unlock: :all)).to be(false)
    end
  end

  context "when the configured group holds pydantic at 2.13.5" do
    let(:lead_index) { 1 }
    let(:available_core_versions) { ["2.49.0"] }
    let(:grouped_dependencies) { [coupled_dependencies.fetch(1)] }
    let(:dependency_files) do
      [
        Dependabot::DependencyFile.new(
          name: "pyproject.toml",
          content: "[project]\nname = \"example\"\nversion = \"0.1.0\"\ndependencies = [\"pydantic\"]\n"
        ),
        Dependabot::DependencyFile.new(
          name: "constraints.txt",
          content: "pydantic==2.13.5\n    # via example (pyproject.toml)\npydantic-core==2.46.5\n    # via pydantic\n"
        )
      ]
    end

    it "does not propose the incompatible pydantic-core bump" do
      expect(checker.latest_version.to_s).to eq("2.49.0")
      expect(checker.can_update?(requirements_to_unlock: :own)).to be(false)
      expect(checker.can_update?(requirements_to_unlock: :all)).to be(false)
    end
  end

  context "when the peer pin is in an included constraints file" do
    let(:lead_index) { 1 }
    let(:group) { nil }
    let(:include_directive) { "-c nested/peer-constraints.txt" }
    let(:peer_pin_content) { "-c ../constraints.txt\npydantic==2.13.5\n" }
    let(:dependency_files) do
      [
        Dependabot::DependencyFile.new(
          name: "constraints.txt",
          content: "#{include_directive}\npydantic-core==2.46.5\n"
        ),
        Dependabot::DependencyFile.new(
          name: "nested/peer-constraints.txt",
          content: "-c ../shared/pins.txt\n"
        ),
        Dependabot::DependencyFile.new(
          name: "shared/pins.txt",
          content: peer_pin_content
        )
      ]
    end

    it "blocks a peer update that violates the included package's exact requirement" do
      expect(checker.can_update?(requirements_to_unlock: :own)).to be(false)
    end

    context "without whitespace before the short-option include path" do
      let(:include_directive) { "-cnested/peer-constraints.txt" }
      let(:peer_pin_content) { "pydantic==2.13.5\n" }

      it "blocks the incompatible update" do
        expect(checker.can_update?(requirements_to_unlock: :own)).to be(false)
      end
    end
  end

  context "when the peer pin is in a parent or sibling constraints file" do
    let(:lead_index) { 1 }
    let(:group) { nil }
    let(:parent_constraints) { "-c constraints.txt\n" }
    let(:dependency_files) do
      [
        Dependabot::DependencyFile.new(name: "constraints.txt", content: "pydantic-core==2.46.5\n"),
        Dependabot::DependencyFile.new(name: "constraints-parent.txt", content: parent_constraints),
        Dependabot::DependencyFile.new(name: "pydantic-pins.txt", content: "pydantic==2.13.5\n")
      ]
    end

    context "with the peer pinned in the consumer itself" do
      let(:parent_constraints) { super() + "pydantic==2.13.5\n" }

      it "blocks the incompatible update" do
        expect(checker.can_update?(requirements_to_unlock: :own)).to be(false)
      end
    end

    context "with the peer pinned in a sibling constraint" do
      let(:parent_constraints) { super() + "-c pydantic-pins.txt\n" }

      it "blocks the incompatible update" do
        expect(checker.can_update?(requirements_to_unlock: :own)).to be(false)
      end
    end

    context "with the peer pinned in a sibling requirements file" do
      let(:parent_constraints) { super() + "-r pydantic-pins.txt\n" }

      it "blocks the incompatible update" do
        expect(checker.can_update?(requirements_to_unlock: :own)).to be(false)
      end
    end

    it "does not consider the pin in an unrelated file" do
      expect(checker.can_update?(requirements_to_unlock: :own)).to be(true)
    end
  end

  context "when a compiled requirements file consumes only the coupled peer pin" do
    let(:dependency_files) do
      super() + [
        Dependabot::DependencyFile.new(
          name: "requirements.in", content: "-cconstraints.txt\npydantic-core\n"
        ),
        Dependabot::DependencyFile.new(name: "requirements.txt", content: "pydantic-core==2.46.5\n")
      ]
    end

    it "rejects the atomic update rather than leaving a stale compiled pin" do
      expect(checker.can_update?(requirements_to_unlock: :all)).to be(false)
    end
  end

  context "with same-named dependencies from another directory in the group" do
    let(:current_dependencies) do
      coupled_dependencies.map do |dep|
        Dependabot::Dependency.new(
          name: dep.name,
          version: dep.version,
          requirements: dep.requirements.map(&:to_h),
          package_manager: package_manager,
          directory: "/current"
        )
      end
    end
    let(:other_directory_dependencies) do
      [["pydantic", "2.12.0"], ["pydantic-core", "2.45.0"]].map do |name, version|
        Dependabot::Dependency.new(
          name: name,
          version: version,
          requirements: [{ file: "constraints.txt", requirement: "==#{version}", groups: [], source: nil }],
          package_manager: package_manager
        )
      end
    end
    let(:group) do
      Dependabot::DependencyGroup.new(name: "pydantic", rules: { "patterns" => ["pydantic*"] }).tap do |group|
        group.dependencies.concat(other_directory_dependencies)
      end
    end
    let(:grouped_dependencies) { current_dependencies }
    let(:checker) do
      described_class.new(
        dependency: current_dependencies.first,
        dependency_files: dependency_files,
        credentials: [],
        dependency_group: group,
        options: { grouped_dependencies: current_dependencies }
      )
    end

    it "builds updates from the current directory's reparsed dependencies" do
      updates = checker.updated_dependencies(requirements_to_unlock: :all)

      expect(updates.to_h { |dep| [dep.name, dep.previous_version] })
        .to eq("pydantic" => "2.13.5", "pydantic-core" => "2.46.5")
      expect(updates.to_h { |dep| [dep.name, dep.previous_requirements.first.requirement_string] })
        .to eq("pydantic" => "==2.13.5", "pydantic-core" => "==2.46.5")
    end
  end

  context "with a security fix for the coupled package" do
    let(:coupled_security_advisories) do
      [Dependabot::SecurityAdvisory.new(
        dependency_name: "pydantic", package_manager: package_manager, vulnerable_versions: ["<= 2.13.5"]
      )]
    end

    it "includes the peer pin needed to install the security fix" do
      updates = checker.updated_dependencies(requirements_to_unlock: :all)

      expect(updates.to_h { |dep| [dep.name, dep.version] })
        .to eq("pydantic" => "2.14.4", "pydantic-core" => "2.50.5")
    end
  end

  context "when the peer is excluded from the group" do
    before { group.dependencies.pop }

    it "does not change the excluded pin" do
      expect(checker.can_update?(requirements_to_unlock: :all)).to be(false)
    end
  end

  context "when the peer version is ignored" do
    let(:grouped_ignored_versions) { { ["", "pydantic-core"] => [">= 2.50"] } }

    it "does not bypass the peer's ignore conditions" do
      expect(checker.can_update?(requirements_to_unlock: :all)).to be(false)
    end
  end

  context "when the group permits only patch updates" do
    before { allow(group).to receive(:update_types).and_return(["patch"]) }

    it "does not bypass group update-type restrictions" do
      expect(checker.can_update?(requirements_to_unlock: :all)).to be(false)
    end
  end

  context "when the peer's latest version is incompatible" do
    before do
      stub_request(:get, "https://pypi.org/pypi/pydantic/2.14.4/json/")
        .to_return(status: 200, body: { info: { requires_dist: ["pydantic-core==2.51.0"] } }.to_json)
    end

    it "does not return a partially compatible update" do
      expect(checker.can_update?(requirements_to_unlock: :all)).to be(false)
    end
  end

  context "when the peer has a security advisory" do
    let(:available_core_versions) { %w(2.50.5 2.51.0) }
    let(:grouped_security_advisories) do
      next {} unless lead_index.zero?

      {
        ["", "pydantic-core"] => [
          Dependabot::SecurityAdvisory.new(
            dependency_name: "pydantic-core",
            package_manager: package_manager,
            vulnerable_versions: ["<= 2.50.5"]
          )
        ]
      }
    end
    let(:coupled_security_advisories) do
      next [] if lead_index.zero?

      [Dependabot::SecurityAdvisory.new(
        dependency_name: "pydantic-core",
        package_manager: package_manager,
        vulnerable_versions: ["<= 2.50.5"]
      )]
    end

    before do
      stub_request(:get, "https://pypi.org/pypi/pydantic/2.14.4/json/")
        .to_return(status: 200, body: { info: { requires_dist: ["pydantic-core==2.50.5"] } }.to_json)
    end

    it "does not choose a vulnerable compatibility release" do
      expect(checker.can_update?(requirements_to_unlock: :all)).to be(false)
    end
  end

  context "when an advisory does not affect the installed version" do
    let(:coupled_security_advisories) do
      [Dependabot::SecurityAdvisory.new(
        dependency_name: "pydantic", package_manager: package_manager, vulnerable_versions: ["<= 2.13.0"]
      )]
    end
    let(:available_pydantic_versions) { %w(2.13.6 2.14.4) }
    let(:available_core_versions) { %w(2.46.6 2.50.5) }

    it "updates to the latest candidate instead of a minimum security fix" do
      updates = checker.updated_dependencies(requirements_to_unlock: :all)

      expect(updates.to_h { |dep| [dep.name, dep.version] })
        .to eq("pydantic" => "2.14.4", "pydantic-core" => "2.50.5")
    end
  end

  context "when the coupled version is not the peer's latest release" do
    let(:available_core_versions) { %w(2.50.5 2.51.0) }

    it "selects the compatible peer release instead of freezing both pins" do
      updates = checker.updated_dependencies(requirements_to_unlock: :all)

      expect(updates.to_h { |dep| [dep.name, dep.version] })
        .to eq("pydantic" => "2.14.4", "pydantic-core" => "2.50.5")
    end

    context "when a patch-only group has both patch and minor peer releases" do
      let(:available_core_versions) { %w(2.46.6 2.50.5) }

      before do
        allow(group).to receive(:update_types).and_return(["patch"])
        stub_request(:get, "https://pypi.org/pypi/pydantic/json").to_return(
          status: 200,
          body: {
            releases: {
              "2.13.6" => [{
                filename: "pydantic-2.13.6.tar.gz",
                url: "https://files.pythonhosted.org/pydantic-2.13.6.tar.gz",
                yanked: false
              }]
            }
          }.to_json
        )
        stub_request(:get, "https://pypi.org/simple/pydantic/")
          .to_return(status: 200, body: "<a href=\"pydantic-2.13.6.tar.gz\">pydantic 2.13.6</a>")
        stub_request(:get, "https://pypi.org/pypi/pydantic/2.13.6/json/")
          .to_return(status: 200, body: { info: { requires_dist: ["pydantic-core>=2.46.6"] } }.to_json)
        stub_request(:get, "https://pypi.org/pypi/pydantic-core/2.46.6/json/")
          .to_return(status: 200, body: { info: { requires_dist: [] } }.to_json)
      end

      it "selects the highest compatible peer allowed by the group's update types" do
        updates = checker.updated_dependencies(requirements_to_unlock: :all)

        expect(updates.to_h { |dep| [dep.name, dep.version] })
          .to eq("pydantic" => "2.13.6", "pydantic-core" => "2.46.6")
      end
    end
  end

  context "when the peer also needs a different resolver" do
    before do
      peer = coupled_dependencies.last
      peer.requirements << Dependabot::DependencyRequirement.create(
        file: "requirements.in", requirement: "==2.46.5", groups: [], source: nil
      )
    end

    it "does not bypass that resolver with a text-only full unlock" do
      expect(checker.can_update?(requirements_to_unlock: :all)).to be(false)
    end
  end
end
