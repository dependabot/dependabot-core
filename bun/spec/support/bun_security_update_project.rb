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

  sig { returns(Manifest) }
  attr_reader :manifest

  sig { returns(T::Hash[String, Manifest]) }
  attr_reader :manifests

  sig { returns(T.nilable(T.any(String, T::Array[String]))) }
  attr_accessor :initial_child_version

  sig { void }
  def initialize
    @registry = T.let(
      WEBrick::HTTPServer.new(
        BindAddress: "127.0.0.1", Port: 0, AccessLog: [], Logger: WEBrick::Log.new(File::NULL, 7)
      ),
      WEBrick::HTTPServer
    )
    @url = T.let("http://127.0.0.1:#{@registry[:Port]}", String)
    @thread = T.let(Thread.new { @registry.start }, Thread)
    @manifest = T.let({ name: "app", private: true, dependencies: { "test-parent" => "1.0.0" } }, Manifest)
    @manifests = T.let({ "package.json" => manifest }, T::Hash[String, Manifest])
    @releases = T.let(default_releases, T::Hash[String, Versions])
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
    @files ||= T.let(build_files, T.nilable(T::Array[Dependabot::DependencyFile]))
  end

  private

  sig { returns(T::Hash[String, Versions]) }
  def default_releases
    {
      "test-child" => { "1.0.0" => {}, "1.0.1" => {} },
      "test-parent" => { "1.0.0" => { "test-child" => "1.0.0" } }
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
      (manifests.keys + %w(bun.lock .npmrc)).map do |name|
        Dependabot::DependencyFile.new(name: name, content: File.read(name))
      end
    end
  end

  sig { params(name: String, releases: Versions).void }
  def serve_package(name, releases)
    versions = releases.to_h do |version, dependencies|
      package = { name: name, version: version, dependencies: dependencies }
      archive = package_archive(JSON.generate(package))
      path = "/#{name}/-/#{name}-#{version}.tgz"
      @registry.mount_proc(path) { |_, res| res.body = archive }
      dist = { tarball: @url + path, integrity: "sha512-#{Digest::SHA512.base64digest(archive)}" }
      [version, package.merge(dist: dist)]
    end
    body = JSON.generate(name: name, versions: versions, "dist-tags" => { latest: releases.keys.last })
    @registry.mount_proc("/#{name}") do |_, res|
      initial = initial_child_version
      res.body = if initial && name == "test-child" && !@files
                   available = Array(initial).to_h { |version| [version, versions.fetch(version)] }
                   JSON.generate(name: name, versions: available, "dist-tags" => { latest: available.keys.last })
                 else
                   body
                 end
    end
    endpoint = %r{https?://127\.0\.0\.1:#{@registry[:Port]}/#{Regexp.escape(name)}(/.*)?$}
    stub_request(:get, endpoint).to_return(body: body)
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
