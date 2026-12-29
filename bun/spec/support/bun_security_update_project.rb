# typed: strict
# frozen_string_literal: true

require "dependabot/bun"
require "rubygems/package"
require "webrick"

# Bun runs outside Ruby, so it needs a loopback registry serving the same packages as WebMock.
class BunSecurityUpdateProject
  extend T::Sig
  include WebMock::API

  Versions = T.type_alias { T::Hash[String, T::Hash[String, String]] }
  Manifest = T.type_alias { T::Hash[Symbol, Object] }

  sig { returns(T::Hash[String, Versions]) }
  attr_reader :releases

  sig { returns(T::Hash[String, Symbol]) }
  attr_reader :dependency_sections

  sig { returns(T::Hash[String, T::Array[String]]) }
  attr_reader :initial_versions

  sig { returns(T.nilable(Dependabot::RequirementsUpdateStrategy)) }
  attr_accessor :strategy

  sig { returns(T::Hash[String, T::Hash[String, String]]) }
  attr_reader :extra_dependencies

  # Extra package.json fields, keyed by "name@version".
  sig { returns(T::Hash[String, Manifest]) }
  attr_reader :package_fields

  sig { returns(Manifest) }
  attr_reader :manifest

  sig { returns(T::Hash[String, Manifest]) }
  attr_reader :manifests

  # Without a range there is no advisory, so the updates are ordinary ones.
  sig { returns(T.nilable(String)) }
  attr_accessor :vulnerable_range

  sig { returns(T::Array[String]) }
  attr_accessor :ignored_versions

  sig { returns(T.nilable(T.any(String, T::Array[String]))) }
  attr_accessor :initial_child_version

  sig { returns(T.nilable(String)) }
  attr_accessor :bunfig

  # Archives, named "name@version", that the registry lists but can't serve.
  sig { returns(T::Array[String]) }
  attr_reader :missing_archives

  sig { params(name: String, version: String).returns(String) }
  def archive_url(name, version)
    "#{@url}/#{name}/-/#{name}-#{version}.tgz"
  end

  sig { void }
  def initialize
    @registry = T.let(
      WEBrick::HTTPServer.new(
        BindAddress: "127.0.0.1", Port: 0, AccessLog: [], Logger: WEBrick::Log.new(File::NULL, 7)
      ),
      WEBrick::HTTPServer
    )
    @url = T.let("http://127.0.0.1:#{@registry[:Port]}", String)
    @thread = T.let(start_registry, Thread)
    @vulnerable_range = T.let("<1.0.1", T.nilable(String))
    @ignored_versions = T.let([], T::Array[String])
    @initial_versions = T.let({}, T::Hash[String, T::Array[String]])
    @manifest = T.let({ name: "app", private: true, dependencies: { "test-parent" => "1.0.0" } }, Manifest)
    @manifests = T.let({ "package.json" => manifest }, T::Hash[String, Manifest])
    @releases = T.let(default_releases, T::Hash[String, Versions])
    @extra_dependencies = T.let({}, T::Hash[String, T::Hash[String, String]])
    @package_fields = T.let({}, T::Hash[String, Manifest])
    @dependency_sections = T.let({}, T::Hash[String, Symbol])
    @missing_archives = T.let([], T::Array[String])
  end

  sig { params(block: T.proc.void).void }
  def self.with_cache(&block)
    old_cache = ENV.fetch("BUN_INSTALL_CACHE_DIR", nil)
    Dir.mktmpdir do |cache|
      ENV["BUN_INSTALL_CACHE_DIR"] = cache
      yield
    ensure
      ENV["BUN_INSTALL_CACHE_DIR"] = old_cache
    end
  end

  sig { void }
  def close
    @registry.shutdown
    @thread.join
  end

  sig { returns(T::Array[Dependabot::DependencyFile]) }
  def files
    return repo_files unless member

    @files ||= T.let(
      Dependabot::Bun::FileFetcher.new(
        source: Dependabot::Source.new(provider: "github", repo: "example/project", directory: "/#{member}"),
        credentials: [],
        repo_contents_path: write_tmp_repo(repo_files, tmp_dir_path: ENV.fetch("BUN_INSTALL_CACHE_DIR"))
      ).files,
      T.nilable(T::Array[Dependabot::DependencyFile])
    )
  end

  sig { returns(T.nilable(String)) }
  attr_accessor :member

  sig { returns(T::Array[Dependabot::DependencyFile]) }
  def repo_files
    @repo_files ||= T.let(build_files, T.nilable(T::Array[Dependabot::DependencyFile]))
  end

  # Changes a manifest without updating the lockfile.
  sig { params(name: String, fields: Object).void }
  def edit_manifest(name, **fields)
    file = T.must(repo_files.find { |candidate| candidate.name == name })
    file.content = JSON.pretty_generate(manifests.fetch(name).merge(fields))
  end

  sig { returns(Dependabot::Dependency) }
  def child
    parsed = Dependabot::Bun::FileParser.new(dependency_files: files, credentials: [], source: nil).parse
    T.must(parsed.find { |dep| dep.name == "test-child" })
  end

  sig { returns(T::Array[Dependabot::SecurityAdvisory]) }
  def advisories
    return [] unless vulnerable_range

    [Dependabot::SecurityAdvisory.new(
      dependency_name: child.name,
      package_manager: "bun",
      vulnerable_versions: Dependabot::Bun::Requirement.requirements_array(vulnerable_range),
      safe_versions: []
    )]
  end

  sig { returns(Dependabot::Bun::UpdateChecker) }
  def checker
    @checker ||= T.let(checker_for(child), T.nilable(Dependabot::Bun::UpdateChecker))
  end

  sig { params(dependency: Dependabot::Dependency).returns(Dependabot::Bun::UpdateChecker) }
  def checker_for(dependency)
    Dependabot::Bun::UpdateChecker.new(
      dependency_files: files,
      credentials: [],
      dependency: dependency,
      ignored_versions: ignored_versions,
      requirements_update_strategy: strategy,
      security_advisories: advisories,
      repo_contents_path: write_tmp_repo(repo_files, tmp_dir_path: ENV.fetch("BUN_INSTALL_CACHE_DIR"))
    )
  end

  sig { returns(Dependabot::UpdateCheckers::VulnerabilityAudit) }
  def audit
    audit_of(child)
  end

  sig { params(dependency: Dependabot::Dependency).returns(Dependabot::UpdateCheckers::VulnerabilityAudit) }
  def audit_of(dependency)
    Dependabot::Bun::UpdateChecker::VulnerabilityAuditor.new(
      dependency: dependency, dependency_files: files, credentials: [], security_advisories: advisories
    ).audit
  end

  sig do
    params(
      requirements_to_unlock: Symbol,
      extra: T::Array[Dependabot::Dependency],
      updates: T::Array[Dependabot::Dependency]
    ).returns(T::Hash[String, String])
  end
  def updated_files(
    requirements_to_unlock: :all,
    extra: [],
    updates: checker.updated_dependencies(requirements_to_unlock: requirements_to_unlock)
  )
    updated = Dir.mktmpdir do |dir|
      Dependabot::Bun::FileUpdater.new(
        dependency_files: files,
        credentials: [],
        repo_contents_path: write_tmp_repo(repo_files, tmp_dir_path: dir),
        dependencies: updates.reject(&:informational_only?) + extra,
        options: { security_updates_only: true }
      ).updated_dependency_files.reject(&:support_file?).to_h { |file| [file.name, T.must(file.content)] }
    end
    verify_lockfile(updated)
    updated
  end

  private

  # Bun must have nothing left to change in the lockfile after an update.
  sig { params(updated: T::Hash[String, String]).void }
  def verify_lockfile(updated)
    Dependabot::SharedHelpers.in_a_temporary_repo_directory do
      contents = repo_files.to_h { |file| [file.name, T.must(file.content)] }
      contents.merge!(updated.transform_keys { |name| Pathname.new(member.to_s).join(name).cleanpath.to_s })
      contents.each do |name, content|
        FileUtils.mkdir_p(File.dirname(name))
        File.write(name, content)
      end
      Dependabot::Bun::Helpers.run_bun_command(%w(install --ignore-scripts --lockfile-only))
      raise "bun.lock doesn't match the manifests" if File.read("bun.lock") != contents["bun.lock"]
    end
  end

  # WEBrick ignores a shutdown that arrives before the server runs, so wait for it.
  sig { returns(Thread) }
  def start_registry
    started = T.let(Thread::Queue.new, Thread::Queue)
    @registry.config[:StartCallback] = -> { started << true }
    thread = Thread.new { @registry.start }
    started.pop
    thread
  end

  sig { returns(T::Hash[String, Versions]) }
  def default_releases
    {
      "test-child" => { "1.0.0" => {}, "1.0.1" => {} },
      "test-parent" => {
        "1.0.0" => { "test-child" => "1.0.0" },
        "1.0.1" => { "test-child" => "1.0.0" },
        "1.0.2" => { "test-child" => "1.0.1" },
        "2.0.0" => { "test-child" => "1.0.1" }
      }
    }
  end

  sig { returns(T::Array[Dependabot::DependencyFile]) }
  def build_files
    releases.each { |name, versions| serve_package(name, versions) }
    Dependabot::SharedHelpers.in_a_temporary_repo_directory do
      manifests.each do |path, data|
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, JSON.pretty_generate(data))
      end
      File.write(".npmrc", "registry=#{@url}/\n")
      self.class.with_cache do
        Dependabot::Bun::Helpers.run_bun_command(%w(install --ignore-scripts --lockfile-only))
      end
      File.write("bunfig.toml", bunfig) if bunfig
      (manifests.keys + %w(bun.lock .npmrc) + Dir["bunfig.toml"]).map do |name|
        Dependabot::DependencyFile.new(name: name, content: File.read(name))
      end
    end
  end

  sig { params(name: String, releases: Versions).void }
  def serve_package(name, releases)
    versions = releases.to_h do |version, dependencies|
      package = package_manifest(name, version, dependencies)
      archive = package_archive(JSON.generate(package))
      url = archive_url(name, version)
      @registry.mount_proc(url.delete_prefix(@url)) do |_, res|
        missing_archives.include?("#{name}@#{version}") ? res.status = 404 : res.body = archive
      end
      dist = { tarball: url, integrity: "sha512-#{Digest::SHA512.base64digest(archive)}" }
      [version, package.merge(dist: dist)]
    end
    body = packument(name, versions)
    @registry.mount_proc("/#{name}") do |_, res|
      initial = name == "test-child" ? initial_child_version : initial_versions[name]
      res.body = if initial && !@repo_files
                   available = Array(initial).to_h { |version| [version, versions.fetch(version)] }
                   packument(name, available)
                 else
                   body
                 end
    end
    endpoint = %r{https?://127\.0\.0\.1:#{@registry[:Port]}/#{Regexp.escape(name)}(/.*)?$}
    stub_request(:get, endpoint).to_return(body: body)
  end

  sig { params(name: String, versions: T::Hash[String, Manifest]).returns(String) }
  def packument(name, versions)
    time = versions.transform_values { Time.now.utc.iso8601 }
    JSON.generate(name: name, versions: versions, time: time, "dist-tags" => { latest: versions.keys.last })
  end

  sig { params(name: String, version: String, dependencies: T::Hash[String, String]).returns(Manifest) }
  def package_manifest(name, version, dependencies)
    section = dependency_sections.fetch(name, :dependencies)
    package = T.let({ name: name, version: version, section => dependencies }, Manifest)
    package[:dependencies] = extra_dependencies.fetch(name) if extra_dependencies.key?(name)
    package.merge(package_fields.fetch("#{name}@#{version}", {}))
  end

  sig { params(content: String).returns(String) }
  def package_archive(content)
    tar = StringIO.new
    Gem::Package::TarWriter.new(tar) do |writer|
      writer.mkdir("package", 0o755)
      writer.add_file_simple("package/package.json", 0o644, content.bytesize) { |file| file.write(content) }
    end
    Zlib.gzip(tar.string)
  end
end
