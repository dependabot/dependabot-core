# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/credential"
require "dependabot/bundler/file_fetcher"
require_common_spec "file_fetchers/shared_examples_for_file_fetchers"

RSpec.describe Dependabot::Bundler::FileFetcher do
  extend T::Sig

  # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
  sig { returns(T::Array[Dependabot::Credential]) }
  let(:credentials) do
    [Dependabot::Credential.new(
      {
        "type" => "git_source",
        "host" => "github.com",
        "username" => "x-access-token",
        "password" => "token"
      }
    )]
  end
  sig { returns(String) }
  let(:url) { github_url + "repos/gocardless/bump/contents/" }
  sig { returns(String) }
  let(:github_url) { "https://api.github.com/" }
  sig { returns(Dependabot::Bundler::FileFetcher) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
  let(:file_fetcher_instance) do
    described_class.new(source: source, credentials: credentials)
  end
  sig { returns(String) }
  let(:directory) { "/" }
  sig { returns(Dependabot::Source) }
  let(:source) do
    Dependabot::Source.new(
      provider: "github",
      repo: "gocardless/bump",
      directory: directory
    )
  end
  # rubocop:enable RSpec/ScatteredLet

  before do
    allow(file_fetcher_instance).to receive(:commit).and_return("sha")
    stub_request(:get, File.join(url, ".ruby-version?ref=sha"))
      .with(headers: { "Authorization" => "token token" })
      .to_return(
        status: 200,
        body: fixture("github", "ruby_version_content.json"),
        headers: { "content-type" => "application/json" }
      )

    stub_request(:get, File.join(url, ".tool-versions?ref=sha"))
      .with(headers: { "Authorization" => "token token" })
      .to_return(
        status: 200,
        body: fixture("github", "tool_versions_content.json"),
        headers: { "content-type" => "application/json" }
      )
    allow(file_fetcher_instance).to receive(:commit).and_return("sha")
  end

  it_behaves_like "a dependency file fetcher"

  context "with a directory" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(String) }
    let(:directory) { "/test" }
    sig { returns(String) }
    let(:url) { "https://api.github.com/repos/gocardless/bump/contents/test" }
    # rubocop:enable RSpec/ScatteredLet

    before do
      stub_request(:get, url + "?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_ruby.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, "Gemfile?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_content.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, "Gemfile.lock?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_lock_content.json"),
          headers: { "content-type" => "application/json" }
        )
    end

    it "fetches the files as normal" do
      expect(file_fetcher_instance.files.count).to eq(3)
      expect(file_fetcher_instance.files.map(&:name))
        .to match_array(%w(Gemfile Gemfile.lock .ruby-version))
    end

    context "when the files can't be found" do
      before do
        stub_request(:get, url + "?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 404,
            headers: { "content-type" => "application/json" }
          )
      end

      it "raises a DirectoryNotFound error" do
        expect { file_fetcher_instance.files }
          .to raise_error(Dependabot::DirectoryNotFound)
      end
    end

    context "when returning a file" do
      before do
        stub_request(:get, url + "?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "gemfile_content.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      it "raises a DirectoryNotFound error" do
        expect { file_fetcher_instance.files }
          .to raise_error(Dependabot::DirectoryNotFound)
      end
    end

    context "without a Gemfile" do
      before do
        stub_request(:get, url + "?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "contents_go_app.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      it "raises a DependencyFileNotFound error" do
        expect { file_fetcher_instance.files }
          .to raise_error(Dependabot::DependencyFileNotFound)
      end
    end
  end

  context "with a .ruby-version file" do
    before do
      stub_request(:get, url + "?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_ruby.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "Gemfile?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_with_ruby_file_content.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "Gemfile.lock?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_lock_content.json"),
          headers: { "content-type" => "application/json" }
        )
    end

    it "fetches the ruby-version file" do
      expect(file_fetcher_instance.files.count).to eq(3)
      expect(file_fetcher_instance.files.map(&:name))
        .to include(".ruby-version")
    end
  end

  context "with a .tool-versions file" do
    before do
      stub_request(:get, url + "?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_ruby_tool_versions.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "Gemfile?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_with_ruby_tool_versions_content.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "Gemfile.lock?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_lock_content.json"),
          headers: { "content-type" => "application/json" }
        )
    end

    it "fetches the tool-versions file" do
      expect(file_fetcher_instance.files.count).to eq(3)
      expect(file_fetcher_instance.files.map(&:name))
        .to include(".tool-versions")
    end
  end

  context "with a custom version file referenced via `ruby file:` option" do
    before do
      stub_request(:get, url + "?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_ruby_with_custom_version_file.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "Gemfile?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_with_ruby_file_option_content.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "Gemfile.lock?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_lock_content.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "custom-ruby-version?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "custom_ruby_version_content.json"),
          headers: { "content-type" => "application/json" }
        )
    end

    it "fetches the custom version file specified by `ruby file:` option" do
      expect(file_fetcher_instance.files.count).to eq(3)
      expect(file_fetcher_instance.files.map(&:name))
        .to include("custom-ruby-version")
    end
  end

  context "with a gems.rb rather than a Gemfile" do
    before do
      stub_request(:get, url + "?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_ruby_bundler_2.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "gems.rb?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_content.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "gems.locked?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_lock_content_bundler_2.json"),
          headers: { "content-type" => "application/json" }
        )
    end

    it "fetches the ruby-version file" do
      expect(file_fetcher_instance.files.count).to eq(3)
      expect(file_fetcher_instance.files.map(&:name))
        .to eq(%w(gems.rb gems.locked .ruby-version))
    end
  end

  context "with a file included with require_relative" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(String) }
    let(:directory) { "/Library/Homebrew/test" }
    sig { returns(String) }
    let(:url) do
      "https://api.github.com/repos/gocardless/bump/contents/Library/" \
        "Homebrew/test"
    end
    sig { returns(String) }
    let(:imported_file_url) do
      "https://api.github.com/repos/gocardless/bump/contents/Library/" \
        "Homebrew/constants.rb"
    end

    # rubocop:enable RSpec/ScatteredLet

    before do
      stub_request(:get, url + "?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_ruby.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "/Gemfile?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_with_require_relative.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "/Gemfile.lock?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_lock_content.json"),
          headers: { "content-type" => "application/json" }
        )
    end

    context "when there is a fetchable path" do
      before do
        stub_request(:get, imported_file_url + "?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "gemfile_lock_content.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      it "fetches the path dependency" do
        expect(file_fetcher_instance.files.count).to eq(4)
        expect(file_fetcher_instance.files.map(&:name))
          .to include("../constants.rb")
      end
    end
  end

  context "with a path dependency" do
    # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
    sig { returns(Dependabot::Config::UpdateConfig) }
    let(:ignored_update_config) do
      Dependabot::Config::UpdateConfig.new(
        ignore_conditions: [
          Dependabot::Config::IgnoreCondition.new(
            dependency_name: "bump-core"
          )
        ]
      )
    end
    sig { returns(String) }
    let(:path_dependency_directory) { "plugins/bump-core" }
    sig { returns(String) }
    let(:path_dependency_gemspec) { "#{path_dependency_directory}/bump-core.gemspec" }
    # rubocop:enable RSpec/ScatteredLet

    before do
      stub_request(:get, url + "?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_ruby.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "Gemfile?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_with_path_content.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "Gemfile.lock?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_lock_with_path_content.json"),
          headers: { "content-type" => "application/json" }
        )
    end

    # `Bundler::Source::Path` re-relativises a lockfile `remote:` against `Bundler.root`, and
    # `..` segments escaping the filesystem root are dropped. Anything reaching further up than
    # `Bundler.root` is deep therefore resolved to a shallower directory than the lockfile named.
    # `Bundler.root` has to be stubbed for this to be exercised at all: in a checkout it sits far
    # enough down that no realistic `remote:` reaches past it.
    context "when the path escapes further up than Bundler.root is deep" do
      # rubocop:disable RSpec/ScatteredLet -- Grouping lets would detach their required Sorbet signatures.
      sig { returns(String) }
      let(:directory) { "/a/b/c/d" }
      sig { returns(String) }
      let(:url) { github_url + "repos/gocardless/bump/contents/a/b/c/d/" }
      # rubocop:enable RSpec/ScatteredLet

      before do
        allow(Bundler).to receive(:root)
          .and_return(Pathname.new("/home/dependabot/dependabot-updater"))

        stub_request(:get, github_url + "repos/gocardless/bump/contents/a/b/c/d?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "contents_ruby.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + "Gemfile?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "gemfile_with_escaping_path_content.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + "Gemfile.lock?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "gemfile_lock_with_escaping_path_content.json"),
            headers: { "content-type" => "application/json" }
          )

        # The only directory stubbed is the one the lockfile actually names. A request for the
        # re-relativised path (`a/vendor/bump-core`) is left unstubbed on purpose, so the wrong
        # target fails loudly rather than 404ing into `PathDependenciesNotReachable`.
        stub_request(:get, github_url + "repos/gocardless/bump/contents/vendor/bump-core?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "contents_ruby_path_directory.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(
          :get,
          github_url + "repos/gocardless/bump/contents/vendor/bump-core/bump-core.gemspec?ref=sha"
        ).with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "gemspec_content.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      it "fetches the gemspec from the directory the lockfile names" do
        expect(file_fetcher_instance.files.map(&:name))
          .to include("../../../../vendor/bump-core/bump-core.gemspec")
      end
    end

    context "when there is a fetchable path" do
      before do
        stub_request(:get, url + "plugins/bump-core?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "contents_ruby_path_directory.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + "plugins/bump-core/bump-core.gemspec?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "gemspec_content.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      it "fetches gemspec from path dependency" do
        expect(file_fetcher_instance.files.count).to eq(4)
        expect(file_fetcher_instance.files.map(&:name))
          .to include("plugins/bump-core/bump-core.gemspec")
      end

      context "when that is nested" do
        before do
          stub_request(:get, url + "plugins/bump-core?ref=sha")
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body:
                fixture("github", "contents_ruby_nested_path_directory.json"),
              headers: { "content-type" => "application/json" }
            )
          stub_request(:get, url + "plugins/bump-core/bump-core?ref=sha")
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: fixture("github", "contents_ruby_path_directory.json"),
              headers: { "content-type" => "application/json" }
            )
          stub_request(
            :get, url + "plugins/bump-core/bump-core/bump-core.gemspec?ref=sha"
          ).with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: fixture("github", "gemspec_content.json"),
              headers: { "content-type" => "application/json" }
            )
          stub_request(:get, url + "plugins/bump-core/another-dep?ref=sha")
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: fixture("github", "contents_ruby_path_directory.json"),
              headers: { "content-type" => "application/json" }
            )
          stub_request(
            :get,
            url + "plugins/bump-core/another-dep/bump-core.gemspec?ref=sha"
          ).with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: fixture("github", "gemspec_content.json"),
              headers: { "content-type" => "application/json" }
            )
        end

        it "fetches gemspec from path dependency" do
          expect(file_fetcher_instance.files.count).to eq(5)
          expect(file_fetcher_instance.files.map(&:name))
            .to include("plugins/bump-core/bump-core/bump-core.gemspec")
          expect(file_fetcher_instance.files.map(&:name))
            .to include("plugins/bump-core/another-dep/bump-core.gemspec")

          expect(WebMock)
            .to have_requested(:get, url + "plugins/bump-core?ref=sha")
            .once
          expect(WebMock)
            .to have_requested(
              :get,
              url + "plugins/bump-core/bump-core/bump-core.gemspec?ref=sha"
            ).once
        end
      end

      context "when that is a submodule" do
        before do
          submodule_details =
            fixture("github", "submodule.json")
            .gsub("d70e943e00a09a3c98c0e4ac9daab112b749cf62", "sha2")
          stub_request(:get, url + "plugins/bump-core?ref=sha")
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: submodule_details,
              headers: { "content-type" => "application/json" }
            )

          sub_url = github_url + "repos/dependabot/manifesto/contents/"
          stub_request(:get, sub_url + "?ref=sha2")
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: fixture("github", "contents_ruby_path_dep_and_dir.json"),
              headers: { "content-type" => "application/json" }
            )
          stub_request(:get, sub_url + "bump-core.gemspec?ref=sha2")
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: fixture("github", "gemspec_content.json"),
              headers: { "content-type" => "application/json" }
            )
          stub_request(:get, sub_url + "bump-core?ref=sha2")
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: "[]",
              headers: { "content-type" => "application/json" }
            )
        end

        it "fetches gemspec from path dependency" do
          expect(file_fetcher_instance.files.count).to eq(4)
          expect(file_fetcher_instance.files.map(&:name))
            .to include("plugins/bump-core/bump-core.gemspec")
        end
      end

      context "without a Gemfile.lock" do
        before do
          stub_request(:get, url + "?ref=sha")
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: fixture("github", "contents_ruby_no_lockfile.json"),
              headers: { "content-type" => "application/json" }
            )

          stub_request(:get, url + ".ruby-version?ref=sha")
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: fixture("github", "ruby_version_content.json"),
              headers: { "content-type" => "application/json" }
            )
        end

        it "fetches gemspec from path dependency" do
          expect(file_fetcher_instance.files.count).to eq(3)
          expect(file_fetcher_instance.files.map(&:name))
            .to include("plugins/bump-core/bump-core.gemspec")
        end
      end
    end

    context "when that has no gemspecs in the path" do
      before do
        stub_request(:get, url + "plugins/bump-core?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: "[]",
            headers: { "content-type" => "application/json" }
          )
      end

      it "raises a PathDependenciesNotReachable error with details" do
        expect { file_fetcher_instance.files }
          .to raise_error(
            Dependabot::PathDependenciesNotReachable,
            "The following path based dependencies could not be retrieved: " \
            "bump-core"
          )
      end

      context "when it has a .specification file" do
        before do
          stub_request(:get, url + "plugins/bump-core?ref=sha")
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: fixture("github", "contents_ruby_with_specification.json"),
              headers: { "content-type" => "application/json" }
            )
          stub_request(
            :get, url + "plugins/bump-core/.specification?ref=sha"
          ).with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: fixture("github", "ruby_version_content.json"),
              headers: { "content-type" => "application/json" }
            )
        end

        it "fetches the .specification from path dependency" do
          expect(file_fetcher_instance.files.count).to eq(4)
          expect(file_fetcher_instance.files.map(&:name))
            .to include("plugins/bump-core/.specification")
        end
      end
    end

    context "when that has an unfetchable directory path" do
      before do
        stub_request(:get, url + "#{path_dependency_directory}?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(status: 404)
        stub_request(:get, url + "plugins?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(status: 404)
      end

      it "raises a PathDependenciesNotReachable error with details" do
        expect { file_fetcher_instance.files }
          .to raise_error(
            Dependabot::PathDependenciesNotReachable,
            "The following path based dependencies could not be retrieved: " \
            "bump-core"
          )
      end

      context "when the path dependency is in the ignore list" do
        sig { returns(Dependabot::Bundler::FileFetcher) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
        let(:file_fetcher_instance) do
          described_class.new(
            source: source,
            credentials: credentials,
            update_config: ignored_update_config
          )
        end

        it "skips the ignored path dependency without raising an error" do
          filenames = file_fetcher_instance.files.map(&:name)
          expect(filenames)
            .not_to include(path_dependency_gemspec)
        end
      end
    end

    context "when the path dependency is reachable and ignored" do
      before do
        stub_request(:get, url + "#{path_dependency_directory}?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "contents_ruby_path_directory.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + "#{path_dependency_gemspec}?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "gemspec_content.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      sig { returns(Dependabot::Bundler::FileFetcher) } # rubocop:disable RSpec/DescribedClass -- Concrete type.
      let(:file_fetcher_instance) do
        described_class.new(
          source: source,
          credentials: credentials,
          update_config: ignored_update_config
        )
      end

      it "still fetches required gemspec files for the ignored path dependency" do
        filenames = file_fetcher_instance.files.map(&:name)
        expect(filenames).to include(path_dependency_gemspec)
      end
    end

    context "when that has a merge conflict" do
      before do
        stub_request(:get, url + "Gemfile.lock?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "gemfile_lock_with_merge_conflict.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      it "raises a DependencyFileNotParseable error with details" do
        expect { file_fetcher_instance.files }.to raise_error do |error|
          expect(error).to be_a(Dependabot::DependencyFileNotParseable)
          expect(error.file_path).to eq("/Gemfile.lock")
        end
      end
    end

    context "when that has a lockfile with an unknown plugin source" do
      before do
        stub_request(:get, url + "Gemfile.lock?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "gemfile_lock_with_unknown_source.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      it "quietly ignores the error" do
        expect(file_fetcher_instance.files.count).to eq(3)
      end
    end
  end

  context "with a child Gemfile" do
    before do
      stub_request(:get, url + "?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "business_files_no_gemspec.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "Gemfile?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_with_eval_content.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "Gemfile.lock?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(status: 404)
    end

    context "when that uses a variable name" do
      before do
        stub_request(:get, url + "Gemfile?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "gemfile_with_eval_variable_content.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      # TODO: ideally we'd be able to handle cases like this
      it "raises a DependencyFileNotParseable error with details" do
        expect { file_fetcher_instance.files }.to raise_error do |error|
          expect(error).to be_a(Dependabot::DependencyFileNotParseable)
          expect(error.file_path).to eq("/Gemfile")
        end
      end
    end

    context "when that has a fetchable path" do
      before do
        stub_request(:get, url + "backend/Gemfile?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "gemfile_content.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      it "fetches the child Gemfile" do
        expect(file_fetcher_instance.files.count).to eq(2)
        expect(file_fetcher_instance.files.map(&:name))
          .to include("backend/Gemfile")
      end

      context "when it is circular" do
        before do
          stub_request(:get, url + "Gemfile?ref=sha")
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: fixture("github", "gemfile_with_circular.json"),
              headers: { "content-type" => "application/json" }
            )
        end

        it "only fetches the additional requirements once" do
          expect(file_fetcher_instance.files.count).to eq(1)
        end
      end

      context "when cascades more than once" do
        before do
          stub_request(:get, url + "backend/Gemfile?ref=sha")
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: fixture("github", "gemfile_with_eval_content.json"),
              headers: { "content-type" => "application/json" }
            )
          stub_request(:get, url + "backend/backend/Gemfile?ref=sha")
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: fixture("github", "gemfile_content.json"),
              headers: { "content-type" => "application/json" }
            )
        end

        it "fetches the additional requirements" do
          expect(file_fetcher_instance.files.count).to eq(3)
          expect(file_fetcher_instance.files.map(&:name))
            .to include("backend/Gemfile")
            .and include("backend/backend/Gemfile")
        end
      end
    end

    context "when that has an unfetchable path" do
      before do
        stub_request(:get, url + "backend/Gemfile?ref=sha")
          .to_return(status: 404)
      end

      it "raises a DependencyFileNotFound error with details" do
        expect { file_fetcher_instance.files }
          .to raise_error(Dependabot::DependencyFileNotFound) do |error|
            expect(error.file_name).to eq("Gemfile")
          end
      end
    end
  end

  context "with a gemspec" do
    before do
      stub_request(:get, url + "?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_ruby_library_locked.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, /#{Regexp.quote(url)}(app|build|data|migr|tests)/)
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: "[]",
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "Gemfile?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_with_gemspec_content.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "Gemfile.lock?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_lock_with_gemspec_content.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "business.gemspec?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemspec_content.json"),
          headers: { "content-type" => "application/json" }
        )
    end

    it "fetches gemspec" do
      expect(file_fetcher_instance.files.count).to eq(4)
      expect(file_fetcher_instance.files.map(&:name))
        .to include("business.gemspec")
    end

    context "when the gemspec loads Ruby version configuration from YAML" do
      before do
        contents = JSON.parse(fixture("github", "contents_ruby_library_locked.json"))
        contents << { "name" => ".standard.yml", "path" => ".standard.yml", "type" => "file" }
        stub_request(:get, url + "?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(status: 200, body: contents.to_json, headers: { "content-type" => "application/json" })

        gemspec = <<~RUBY
          require "yaml"
          ruby_version = YAML.load_file(".standard.yml")["ruby_version"]
          Gem::Specification.new do |spec|
            spec.required_ruby_version = ">= \#{ruby_version}.0"
          end
        RUBY
        stub_request(:get, url + "business.gemspec?ref=sha")
          .to_return(
            status: 200,
            body: { name: "business.gemspec", content: Base64.strict_encode64(gemspec), encoding: "base64" }.to_json,
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + ".standard.yml?ref=sha")
          .to_return(
            status: 200,
            body: { name: ".standard.yml", content: Base64.strict_encode64("ruby_version: 2.6\n"),
                    encoding: "base64" }.to_json,
            headers: { "content-type" => "application/json" }
          )
      end

      it "fetches the YAML file needed to evaluate the gemspec" do
        expect(file_fetcher_instance.files.map(&:name)).to include(".standard.yml")
      end

      context "when the YAML file is missing but the gemspec guards its load" do
        before do
          contents = JSON.parse(fixture("github", "contents_ruby_library_locked.json"))
          contents << { "name" => "missing.yml", "path" => "missing.yml", "type" => "file" }
          stub_request(:get, url + "?ref=sha")
            .with(headers: { "Authorization" => "token token" })
            .to_return(status: 200, body: contents.to_json, headers: { "content-type" => "application/json" })

          gemspec = <<~RUBY
            require "yaml"
            ruby_version = YAML.load_file("missing.yml")["ruby_version"] if File.exist?("missing.yml")
            Gem::Specification.new { |spec| spec.name = "business" }
          RUBY
          stub_request(:get, url + "business.gemspec?ref=sha")
            .to_return(
              status: 200,
              body: { name: "business.gemspec", content: Base64.strict_encode64(gemspec), encoding: "base64" }.to_json,
              headers: { "content-type" => "application/json" }
            )
          stub_request(:get, url + "missing.yml?ref=sha")
            .to_return(status: 404, headers: { "content-type" => "application/json" })
        end

        it "skips the missing optional file" do
          expect(file_fetcher_instance.files.map(&:name)).not_to include("missing.yml")
        end
      end
    end

    context "when that has a path specified" do
      before do
        stub_request(:get, url + "Gemfile?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "gemfile_with_path_gemspec_content.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + "?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "contents_ruby_no_lockfile.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + "dev?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "contents_ruby_library.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, url + "dev/business.gemspec?ref=sha")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "gemspec_content.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      it "fetches gemspec" do
        expect(file_fetcher_instance.files.count).to eq(3)
        expect(file_fetcher_instance.files.map(&:name))
          .to include("dev/business.gemspec")
      end
    end
  end

  context "with only a gemspec and a Gemfile" do
    before do
      stub_request(:get, url + "?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_ruby_library.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "Gemfile?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_with_gemspec_content.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "business.gemspec?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemspec_content.json"),
          headers: { "content-type" => "application/json" }
        )
    end

    it "fetches gemspec" do
      expect(file_fetcher_instance.files.count).to eq(3)
      expect(file_fetcher_instance.files.map(&:name))
        .to include("business.gemspec")
    end
  end

  context "with multiple gemspecs" do
    before do
      stub_request(:get, url + "?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_ruby_multiple_gemspecs.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "Gemfile?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_with_gemspec_content.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "business.gemspec?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemspec_content.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "another.gemspec?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemspec_content.json"),
          headers: { "content-type" => "application/json" }
        )
    end

    it "fetches gemspecs" do
      expect(file_fetcher_instance.files.count).to eq(4)
      expect(file_fetcher_instance.files.map(&:name))
        .to include("business.gemspec")
      expect(file_fetcher_instance.files.map(&:name))
        .to include("another.gemspec")
    end
  end

  context "with only a gemspec" do
    before do
      stub_request(:get, url + "?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_ruby_library_no_gemfile.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "business.gemspec?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemspec_content.json"),
          headers: { "content-type" => "application/json" }
        )
    end

    it "fetches the gemspec" do
      expect(file_fetcher_instance.files.count).to eq(1)
      expect(file_fetcher_instance.files.map(&:name))
        .to include("business.gemspec")
    end
  end

  context "with only a Gemfile" do
    before do
      stub_request(:get, url + "?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "business_files_no_gemspec.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "Gemfile?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_content.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "Gemfile.lock?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(status: 404)
    end

    it "fetches the Gemfile" do
      expect(file_fetcher_instance.files.count).to eq(1)
      expect(file_fetcher_instance.files.map(&:name))
        .to include("Gemfile")
    end
  end

  context "with only a Gemfile.lock" do
    before do
      stub_request(:get, url + "?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "business_files_no_gemspec.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, url + "Gemfile?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(status: 404)

      stub_request(:get, url + "Gemfile.lock?ref=sha")
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "gemfile_lock_content.json"),
          headers: { "content-type" => "application/json" }
        )
    end

    it "raises a helpful error" do
      expect { file_fetcher_instance.files }
        .to raise_error do |error|
          expect(error).to be_a(Dependabot::DependencyFileNotFound)
          expect(error.file_path).to eq("/Gemfile")
        end
    end
  end
end
