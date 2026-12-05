# frozen_string_literal: true

Gem::Specification.new do |spec|
  common_gemspec =
    Bundler.load_gemspec_uncached("../common/dependabot-common.gemspec")

  spec.name         = "dependabot-omnibus"
  spec.summary      = "Meta-package that provides all the gems included in Dependabot"
  spec.description  = "Dependabot-Omnibus provides all the gems included in Dependabot. " \
                      "Dependabot provides automated dependency updates for multiple package managers."

  spec.author       = common_gemspec.author
  spec.email        = common_gemspec.email
  spec.homepage     = common_gemspec.homepage
  spec.license      = common_gemspec.license

  spec.metadata = {
    "bug_tracker_uri" => common_gemspec.metadata["bug_tracker_uri"],
    "changelog_uri" => common_gemspec.metadata["changelog_uri"]
  }

  spec.version = common_gemspec.version
  spec.required_ruby_version = common_gemspec.required_ruby_version
  spec.required_rubygems_version = common_gemspec.required_ruby_version

  spec.require_path = "lib"
  spec.files        = ["lib/dependabot/omnibus.rb"]

  spec.add_dependency "dependabot-apm", Dependabot::VERSION
  spec.add_dependency "dependabot-bazel", Dependabot::VERSION
  spec.add_dependency "dependabot-bun", Dependabot::VERSION
  spec.add_dependency "dependabot-bundler", Dependabot::VERSION
  spec.add_dependency "dependabot-cargo", Dependabot::VERSION
  spec.add_dependency "dependabot-common", Dependabot::VERSION
  spec.add_dependency "dependabot-composer", Dependabot::VERSION
  spec.add_dependency "dependabot-conda", Dependabot::VERSION
  spec.add_dependency "dependabot-deno", Dependabot::VERSION
  spec.add_dependency "dependabot-devcontainers", Dependabot::VERSION
  spec.add_dependency "dependabot-docker", Dependabot::VERSION
  spec.add_dependency "dependabot-docker_compose", Dependabot::VERSION
  spec.add_dependency "dependabot-dotnet_sdk", Dependabot::VERSION
  spec.add_dependency "dependabot-elm", Dependabot::VERSION
  spec.add_dependency "dependabot-flux_helmrelease", Dependabot::VERSION
  spec.add_dependency "dependabot-github_actions", Dependabot::VERSION
  spec.add_dependency "dependabot-git_submodules", Dependabot::VERSION
  spec.add_dependency "dependabot-go_modules", Dependabot::VERSION
  spec.add_dependency "dependabot-gradle", Dependabot::VERSION
  spec.add_dependency "dependabot-helm", Dependabot::VERSION
  spec.add_dependency "dependabot-hex", Dependabot::VERSION
  spec.add_dependency "dependabot-julia", Dependabot::VERSION
  spec.add_dependency "dependabot-maven", Dependabot::VERSION
  spec.add_dependency "dependabot-nix", Dependabot::VERSION
  spec.add_dependency "dependabot-npm_and_yarn", Dependabot::VERSION
  spec.add_dependency "dependabot-nuget", Dependabot::VERSION
  spec.add_dependency "dependabot-opentofu", Dependabot::VERSION
  spec.add_dependency "dependabot-pre_commit", Dependabot::VERSION
  spec.add_dependency "dependabot-pub", Dependabot::VERSION
  spec.add_dependency "dependabot-python", Dependabot::VERSION
  spec.add_dependency "dependabot-rust_toolchain", Dependabot::VERSION
  spec.add_dependency "dependabot-sbt", Dependabot::VERSION
  spec.add_dependency "dependabot-swift", Dependabot::VERSION
  spec.add_dependency "dependabot-terraform", Dependabot::VERSION
  spec.add_dependency "dependabot-uv", Dependabot::VERSION
  spec.add_dependency "dependabot-vcpkg", Dependabot::VERSION

  common_gemspec.development_dependencies.each do |dep|
    spec.add_development_dependency dep.name, *dep.requirement.as_list
  end
end
