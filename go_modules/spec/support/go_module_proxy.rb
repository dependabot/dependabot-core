# typed: strong
# frozen_string_literal: true

require "dependabot/shared_helpers"

module GoModuleProxy
  extend T::Sig
  extend T::Helpers

  requires_ancestor { RSpec::Core::ExampleGroup }

  sig { params(_blk: T.proc.void).void }
  def self.with_proxy(&_blk)
    original_env = ENV.to_h
    Dir.mktmpdir do |dir|
      ENV.update(
        "GOPROXY" => "file://#{dir}",
        "GOSUMDB" => "off",
        "GONOPROXY" => "none",
        "GOMODCACHE" => "#{dir}/cache",
        "GOFLAGS" => "-modcacherw"
      )
      yield
    ensure
      ENV.replace(original_env)
    end
  end

  sig { params(module_path: String, version: String, files: T::Array[Dependabot::DependencyFile]).void }
  def publish_go_module(module_path, version, files)
    provider = write_tmp_repo(files)
    version_dir = File.join(ENV.fetch("GOPROXY").delete_prefix("file://"), "#{module_path}/@v")
    FileUtils.mkdir_p(version_dir)
    File.open("#{version_dir}/list", "a") { |file| file.puts(version) }
    File.write("#{version_dir}/#{version}.info", JSON.generate(Version: version, Time: "2025-01-01T00:00:00Z"))
    File.write("#{version_dir}/#{version}.mod", T.must(files.find { |file| file.name == "go.mod" }).content)
    Dependabot::SharedHelpers.run_shell_command(
      ["git", "-C", provider, "archive", "--format=zip", "--prefix=#{module_path}@#{version}/",
       "--output=#{version_dir}/#{version}.zip", "HEAD"]
    )
  end
end
