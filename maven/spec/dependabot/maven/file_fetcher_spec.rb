# typed: false
# Sorbet cannot resolve the child-context filenames fixture. https://srb.help/7003
# frozen_string_literal: true

require "spec_helper"
require "dependabot/maven/file_fetcher"
require "dependabot/maven/file_parser/wrapper_mojo"
require "dependabot/maven/file_updater/wrapper_updater"
require_common_spec "file_fetchers/shared_examples_for_file_fetchers"

RSpec.describe Dependabot::Maven::FileFetcher do
  let(:credentials) do
    [{
      "type" => "git_source",
      "host" => "github.com",
      "username" => "x-access-token",
      "password" => "token"
    }]
  end
  let(:url) { github_url + "repos/gocardless/bump/contents/" }
  let(:github_url) { "https://api.github.com/" }
  let(:directory) { "/" }
  let(:source) do
    Dependabot::Source.new(
      provider: "github",
      repo: "gocardless/bump",
      directory: directory
    )
  end

  let(:file_fetcher_instance) do
    described_class.new(source: source, credentials: credentials, repo_contents_path: nil)
  end

  before do
    allow(file_fetcher_instance).to receive(:commit).and_return("sha")

    stub_request(:get, File.join(url, ".mvn?ref=sha"))
      .with(headers: { "Authorization" => "token token" })
      .to_return(
        status: 404
      )
    allow(file_fetcher_instance).to receive(:commit).and_return("sha")

    stub_request(:get, File.join(url, ".mvn?ref=sha"))
      .with(headers: { "Authorization" => "token token" })
      .to_return(
        status: 404
      )
    stub_request(:get, /.*\?ref=sha/)
      .with(headers: { "Authorization" => "token token" })
      .to_return(
        status: 404
      )
    allow(file_fetcher_instance).to receive(:commit).and_return("sha")

    stub_request(:get, File.join(url, ".mvn?ref=sha"))
      .with(headers: { "Authorization" => "token token" })
      .to_return(
        status: 404
      )
    stub_request(:get, /.*\?ref=sha/)
      .with(headers: { "Authorization" => "token token" })
      .to_return(
        status: 404
      )
  end

  it_behaves_like "a dependency file fetcher"

  describe ".required_files_in?" do
    subject { described_class.required_files_in?(filenames) }

    context "with only a pom.xml" do
      let(:filenames) { %w(pom.xml) }

      it { is_expected.to be(true) }
    end

    context "with pom.xml and any other valid .xml" do
      let(:filenames) { %w(pom.xml othermodule.xml) }

      it { is_expected.to be(true) }
    end

    context "with only an extensions.xml" do
      let(:filenames) { %w(extensions.xml) }

      it { is_expected.to be(false) }
    end

    context "with an extensions.xml and a valid pom.xml file" do
      let(:filenames) { %w(extensions.xml pom.xml) }

      it { is_expected.to be(true) }
    end

    context "with a non .xml file" do
      let(:filenames) { %w(nonxml.txt) }

      it { is_expected.to be(false) }
    end

    context "with no files passed" do
      let(:filenames) { %w() }

      it { is_expected.to be(false) }
    end
  end

  context "with a basic pom" do
    before do
      stub_request(:get, File.join(url, "pom.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_java_basic_pom.json"),
          headers: { "content-type" => "application/json" }
        )
    end

    context "without extensions.xml" do
      before do
        stub_request(:get, File.join(url, ".mvn/extensions.xml?ref=sha"))
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 404
          )
      end

      it "only fetches the pom.xml" do
        expect(file_fetcher_instance.files.count).to eq(1)
        expect(file_fetcher_instance.files.map(&:name))
          .to match_array(%w(pom.xml))
      end
    end

    context "with extensions.xml" do
      before do
        stub_request(:get, File.join(url, ".mvn?ref=sha"))
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "contents_mvn_directory.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, File.join(url, ".mvn/extensions.xml?ref=sha"))
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "contents_java_extensions_xml.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      it "fetches the pom.xml and extensions.xml" do
        expect(file_fetcher_instance.files.count).to eq(2)
        expect(file_fetcher_instance.files.map(&:name))
          .to match_array(%w(pom.xml .mvn/extensions.xml))
      end
    end
  end

  context "with a multimodule pom" do
    before do
      stub_request(:get, File.join(url, "pom.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_java_multimodule_pom.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, "util/pom.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_java_basic_pom.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, "business-app/pom.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_java_basic_pom.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, "legacy/pom.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_java_basic_pom.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, ".mvn/extensions.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 404
        )
    end

    it "fetches the poms" do
      expect(file_fetcher_instance.files.count).to eq(4)
      expect(file_fetcher_instance.files.map(&:name))
        .to match_array(
          %w(pom.xml util/pom.xml business-app/pom.xml legacy/pom.xml)
        )
    end

    context "when the repo uses submodules" do
      before do
        stub_request(:get, File.join(url, "util/pom.xml?ref=sha"))
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 404,
            headers: { "content-type" => "application/json" }
          )

        submodule_details =
          fixture("github", "submodule.json")
          .gsub("d70e943e00a09a3c98c0e4ac9daab112b749cf62", "sha2")
        stub_request(:get, File.join(url, "util?ref=sha"))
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
        stub_request(:get, sub_url + "pom.xml?ref=sha2")
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "contents_java_basic_pom.json"),
            headers: { "content-type" => "application/json" }
          )
        stub_request(:get, File.join(url, ".mvn/extensions.xml?ref=sha"))
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 404
          )
      end

      it "doesn't fetch the submodule pom (which we couldn't update)" do
        expect(file_fetcher_instance.files.count).to eq(3)
        expect(file_fetcher_instance.files.map(&:name))
          .to match_array(
            %w(pom.xml business-app/pom.xml legacy/pom.xml)
          )
      end
    end

    context "when the repo for a child module is missing" do
      before do
        stub_request(:get, File.join(url, "util/pom.xml?ref=sha"))
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 404,
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, File.join(url, "util?ref=sha"))
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 404,
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, File.join(url, ".mvn/extensions.xml?ref=sha"))
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 404
          )
      end

      it "raises a Dependabot::DependencyFileNotFound error" do
        expect { file_fetcher_instance.files }
          .to raise_error(Dependabot::DependencyFileNotFound) do |error|
            expect(error.file_path).to eq("/util/pom.xml")
          end
      end
    end

    context "with a nested multimodule pom" do
      before do
        stub_request(:get, File.join(url, "util/pom.xml?ref=sha"))
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "contents_java_multimodule_pom.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, File.join(url, "util/util/pom.xml?ref=sha"))
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "contents_java_basic_pom.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, File.join(url, "util/business-app/pom.xml?ref=sha"))
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "contents_java_basic_pom.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, File.join(url, "util/legacy/pom.xml?ref=sha"))
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "contents_java_basic_pom.json"),
            headers: { "content-type" => "application/json" }
          )

        stub_request(:get, File.join(url, ".mvn/extensions.xml?ref=sha"))
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 404
          )
      end

      it "fetches the poms" do
        expect(file_fetcher_instance.files.count).to eq(7)
        expect(file_fetcher_instance.files.map(&:name))
          .to match_array(
            %w(
              pom.xml util/pom.xml business-app/pom.xml legacy/pom.xml
              util/util/pom.xml util/legacy/pom.xml util/business-app/pom.xml
            )
          )
      end

      context "when asked to fetch only a subdirectory" do
        before do
          stub_request(:get, File.join(url, "util/util/.mvn?ref=sha"))
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 404
            )
          stub_request(:get, File.join(url, "util/util/.mvn/extensions.xml?ref=sha"))
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 404
            )
        end

        let(:directory) { "/util/util" }

        it "fetches the relevant pom" do
          expect(file_fetcher_instance.files.map(&:name)).to eq(%w(pom.xml))
        end
      end

      context "when multiple poms require the same file" do
        before do
          stub_request(:get, File.join(url, "util/legacy/pom.xml?ref=sha"))
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: fixture("github", "contents_java_relative_module_pom.json"),
              headers: { "content-type" => "application/json" }
            )
        end

        it "fetches the poms uniquely" do
          expect(file_fetcher_instance.files.count).to eq(7)
          expect(file_fetcher_instance.files.map(&:name))
            .to match_array(
              %w(
                pom.xml util/pom.xml business-app/pom.xml legacy/pom.xml
                util/util/pom.xml util/legacy/pom.xml util/business-app/pom.xml
              )
            )
          expect(WebMock).to have_requested(
            :get,
            File.join(url, "util/util/pom.xml?ref=sha")
          ).once
        end
      end
    end
  end

  context "with a multimodule custom named child poms" do
    before do
      stub_request(:get, File.join(url, "pom.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_java_multimodule_different_pom_names.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, "submodule-one/pom.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_java_basic_pom.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, "submodule-three/some-other-name.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_java_basic_pom.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, "submodule-two/notpom.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_java_basic_pom.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, ".mvn/extensions.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 404
        )
    end

    it "fetches the child poms with different names" do
      expect(file_fetcher_instance.files.count).to eq(4)
      expect(file_fetcher_instance.files.map(&:name))
        .to match_array(
          %w(pom.xml submodule-one/pom.xml submodule-three/some-other-name.xml submodule-two/notpom.xml)
        )
    end
  end

  context "with a module that is a directory whose name ends in .xml" do
    before do
      stub_request(:get, File.join(url, "pom.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_java_multimodule_xml_directory.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, "submodule-one/pom.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_java_basic_pom.json"),
          headers: { "content-type" => "application/json" }
        )

      # A directory whose name ends in `.xml` (or even `pom.xml`) must not be
      # mistaken for a pom file. The fetcher tries the inner pom.xml first, so a
      # directory-named module resolves straight to its `pom.xml`.
      ["com.example.xml", "com.example.pom.xml"].each do |dir|
        stub_request(:get, File.join(url, "#{dir}/pom.xml?ref=sha"))
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "contents_java_basic_pom.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      stub_request(:get, File.join(url, ".mvn/extensions.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 404
        )
    end

    it "fetches the pom from inside each xml-suffixed directory" do
      expect(file_fetcher_instance.files.map(&:name))
        .to match_array(
          %w(pom.xml submodule-one/pom.xml com.example.xml/pom.xml com.example.pom.xml/pom.xml)
        )
    end
  end

  context "with a parent pom with custom name" do
    before do
      stub_request(:get, File.join(url, "pom.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_java_parent_pom_custom_name.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, "parentpom.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_java_parent_pom_custom_name_parent.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, ".mvn/extensions.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 404
        )
    end

    it "fetches the parent pom" do
      expect(file_fetcher_instance.files.count).to eq(2)
      expect(file_fetcher_instance.files.map(&:name))
        .to match_array(
          %w(pom.xml parentpom.xml)
        )
    end
  end

  context "with a project with multiple related and unrelated maven modules inside" do
    before do
      stub_request(:get, File.join(url, "parent_modules_project/pom.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "parent_modules_root_pom.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(
        :get,
        File.join(url, "parent_modules_project/pom_with_parent_groupid/pom_with_parent/pom.xml?ref=sha")
      )
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "parent_modules_pom_with_parent.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, "parent_modules_project/pom_with_parent_groupid/pom_parent.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "parent_modules_parent_of_pom_with_parent.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, "parent_modules_project/pom_with_no_parent/pom.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "parent_modules_no_parent_pom.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, "parent_modules_project/pom_with_implicit_parent_path/pom.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "parent_modules_implicit_parent_pom.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, "parent_modules_project/different_version/pom.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "parent_modules_different_version_pom.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, "parent_modules_project/different_group_id/pom.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "parent_modules_different_group_pom.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, "parent_modules_project/different_artifact_id/pom.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "parent_modules_different_artifact_pom.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, "parent_modules_project/pom_with_parent_groupid/pom_with_parent/.mvn?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 404
        )

      stub_request(:get, File.join(url, "parent_modules_project/pom_with_no_parent/.mvn?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 404
        )

      stub_request(:get, File.join(url, "parent_modules_project/pom_with_implicit_parent_path/.mvn?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 404
        )

      stub_request(:get, File.join(url, "parent_modules_project/different_version/.mvn?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 404
        )

      stub_request(:get, File.join(url, "parent_modules_project/different_group_id/.mvn?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 404
        )

      stub_request(:get, File.join(url, "parent_modules_project/different_artifact_id/.mvn?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 404
        )

      stub_request(:get, File.join(url, ".mvn/extensions.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 404
        )
    end

    context "when asked to fetch a pom with a parent which has inherited group id" do
      let(:directory) { "/parent_modules_project/pom_with_parent_groupid/pom_with_parent" }

      it "fetches the relevant poms" do
        expect(file_fetcher_instance.files.count).to eq(3)
        expect(file_fetcher_instance.files.map(&:name))
          .to match_array(%w(pom.xml ../pom_parent.xml ../../pom.xml))
      end
    end

    context "when asked to fetch a pom with no parent defined" do
      let(:directory) { "/parent_modules_project/pom_with_no_parent" }

      it "fetches only this pom" do
        expect(file_fetcher_instance.files.map(&:name)).to eq(%w(pom.xml))
      end
    end

    context "when asked to fetch a pom with an implicit path to parent defined" do
      let(:directory) { "/parent_modules_project/pom_with_implicit_parent_path" }

      it "fetches only both this pom and its implicit parent" do
        expect(file_fetcher_instance.files.count).to eq(2)
        expect(file_fetcher_instance.files.map(&:name))
          .to match_array(%w(pom.xml ../pom.xml))
      end
    end

    context "when asked to fetch a pom which local parent has different version" do
      let(:directory) { "/parent_modules_project/different_version" }

      it "fetches only this pom" do
        expect(file_fetcher_instance.files.map(&:name)).to eq(%w(pom.xml))
      end
    end

    context "when asked to fetch a pom which local parent has different groupId" do
      let(:directory) { "/parent_modules_project/different_group_id" }

      it "fetches only this pom" do
        expect(file_fetcher_instance.files.map(&:name)).to eq(%w(pom.xml))
      end
    end

    context "when asked to fetch a pom which local parent has different artifactId" do
      let(:directory) { "/parent_modules_project/different_artifact_id" }

      it "fetches only this pom" do
        expect(file_fetcher_instance.files.map(&:name)).to eq(%w(pom.xml))
      end
    end
  end

  context "with a maven wrapper" do
    before do
      stub_request(:get, File.join(url, "pom.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(
          status: 200,
          body: fixture("github", "contents_java_basic_pom.json"),
          headers: { "content-type" => "application/json" }
        )

      stub_request(:get, File.join(url, ".mvn/extensions.xml?ref=sha"))
        .with(headers: { "Authorization" => "token token" })
        .to_return(status: 404)
    end

    context "when the maven_wrapper_updater experiment is disabled" do
      before do
        allow(Dependabot::Experiments).to receive(:enabled?).and_call_original
        allow(Dependabot::Experiments).to receive(:enabled?)
          .with(:maven_wrapper_updater).and_return(false)

        stub_request(:get, File.join(url, ".mvn/wrapper/maven-wrapper.properties?ref=sha"))
          .with(headers: { "Authorization" => "token token" })
          .to_return(
            status: 200,
            body: fixture("github", "maven-wrapper.properties.json"),
            headers: { "content-type" => "application/json" }
          )
      end

      it "does not fetch wrapper files" do
        expect(file_fetcher_instance.files.map(&:name)).to eq(%w(pom.xml))
      end
    end

    context "when the maven_wrapper_updater experiment is enabled" do
      before do
        allow(Dependabot::Experiments).to receive(:enabled?).and_call_original
        allow(Dependabot::Experiments).to receive(:enabled?)
          .with(:maven_wrapper_updater).and_return(true)
      end

      context "when maven-wrapper.properties is absent" do
        it "fetches only pom.xml" do
          expect(file_fetcher_instance.files.map(&:name)).to eq(%w(pom.xml))
        end
      end

      context "when a bin wrapper is present" do
        before do
          root_contents = %w(mvnw mvnw.cmd mvnwDebug mvnwDebug.cmd).map do |script|
            JSON.parse(fixture("github", "#{script}.json"))
          end
          stub_request(:get, url + "?ref=sha")
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: root_contents.to_json,
              headers: { "content-type" => "application/json" }
            )

          properties_response = JSON.parse(fixture("github", "maven-wrapper.properties.json"))
          properties_response["content"] = Base64.encode64(
            fixture("wrapper_files", "maven-wrapper-3.9.6-bin.properties")
          )
          wrapper_contents = [
            JSON.parse(fixture("github", "maven-wrapper.properties.json")),
            JSON.parse(fixture("github", "maven-wrapper.jar.json"))
          ]
          stub_request(:get, File.join(url, ".mvn/wrapper?ref=sha"))
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: wrapper_contents.to_json,
              headers: { "content-type" => "application/json" }
            )
          stub_request(:get, File.join(url, ".mvn/wrapper/maven-wrapper.properties?ref=sha"))
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: properties_response.to_json,
              headers: { "content-type" => "application/json" }
            )

          %w(mvnw mvnw.cmd mvnwDebug mvnwDebug.cmd).each do |script|
            stub_request(:get, File.join(url, "#{script}?ref=sha"))
              .with(headers: { "Authorization" => "token token" })
              .to_return(
                status: 200,
                body: fixture("github", "#{script}.json"),
                headers: { "content-type" => "application/json" }
              )
          end
          stub_request(:get, File.join(url, ".mvn/wrapper/maven-wrapper.jar?ref=sha"))
            .with(headers: { "Authorization" => "token token" })
            .to_return(
              status: 200,
              body: fixture("github", "maven-wrapper.jar.json"),
              headers: { "content-type" => "application/json" }
            )
        end

        it "fetches properties, scripts, and the base64-encoded wrapper JAR" do
          files = file_fetcher_instance.files
          expect(files.map(&:name)).to contain_exactly(
            "pom.xml",
            ".mvn/wrapper/maven-wrapper.properties",
            "mvnw",
            "mvnw.cmd",
            "mvnwDebug",
            "mvnwDebug.cmd",
            ".mvn/wrapper/maven-wrapper.jar"
          )
          expect(files.find { |file| file.name == "mvnw" }&.mode)
            .to eq(Dependabot::DependencyFile::Mode::EXECUTABLE)
          expect(files.find { |file| file.name == ".mvn/wrapper/maven-wrapper.jar" }&.content_encoding)
            .to eq(Dependabot::DependencyFile::ContentEncoding::BASE64)
        end

        context "when Maven configuration is present" do
          before do
            config_response = JSON.parse(fixture("github", "maven-wrapper.properties.json"))
            config_response["name"] = "maven.config"
            config_response["path"] = ".mvn/maven.config"
            config_response["content"] = Base64.encode64(
              "-Drevision=1.0.0\n--global-settings=.mvn/global-settings.xml\n"
            )
            settings_response = config_response.merge(
              "name" => "global-settings.xml",
              "path" => ".mvn/global-settings.xml",
              "content" => Base64.encode64("<settings/>")
            )
            stub_request(:get, File.join(url, ".mvn?ref=sha"))
              .with(headers: { "Authorization" => "token token" })
              .to_return(
                status: 200,
                body: [config_response, settings_response].to_json,
                headers: { "content-type" => "application/json" }
              )
            stub_request(:get, File.join(url, ".mvn/maven.config?ref=sha"))
              .with(headers: { "Authorization" => "token token" })
              .to_return(
                status: 200,
                body: config_response.to_json,
                headers: { "content-type" => "application/json" }
              )
            stub_request(:get, File.join(url, ".mvn/global-settings.xml?ref=sha"))
              .with(headers: { "Authorization" => "token token" })
              .to_return(
                status: 200,
                body: settings_response.to_json,
                headers: { "content-type" => "application/json" }
              )
          end

          it "fetches it as a support file" do
            config = file_fetcher_instance.files.find { |file| file.name == ".mvn/maven.config" }
            expect(config.content).to eq("-Drevision=1.0.0\n--global-settings=.mvn/global-settings.xml\n")
            expect(config).to be_support_file
            settings = file_fetcher_instance.files.find { |file| file.name == ".mvn/global-settings.xml" }
            expect(settings.content).to eq("<settings/>")
            expect(settings).to be_support_file
          end
        end
      end
    end
  end

  describe "#files (cloned repo)" do
    subject(:fetched_files) { file_fetcher_instance.files }

    let(:file_fetcher_instance) do
      described_class.new(source: source, credentials: credentials, repo_contents_path: repo_contents_path)
    end
    let(:repo_contents_path) { build_tmp_repo("xml_directory_module") }

    before { allow(file_fetcher_instance).to receive(:commit).and_return("sha") }

    context "with a wrapper and a revision in Maven configuration" do
      let(:repo_contents_path) { build_tmp_repo("wrapper_revision") }

      before do
        allow(Dependabot::Experiments).to receive(:enabled?).and_call_original
        allow(Dependabot::Experiments).to receive(:enabled?).with(:maven_wrapper_updater).and_return(true)
      end

      it "includes the configuration needed to build the temporary wrapper project" do
        files = fetched_files
        config = files.find { |file| file.name == ".mvn/maven.config" }
        expect(config).to be_support_file
        settings = files.find { |file| file.name == ".mvn/global-settings.xml" }
        expect(settings).to be_support_file
        properties = files.find { |file| file.name == ".mvn/wrapper/maven-wrapper.properties" }
        dependencies = Dependabot::Maven::FileParser::WrapperMojo.resolve_dependencies(properties)
        dependency = dependencies.find { |dep| dep.name == "org.apache.maven:apache-maven" }
        updater = Dependabot::Maven::FileUpdater::WrapperUpdater.new(
          dependency_files: files, dependency: dependency, credentials: []
        )
        allow(Dependabot::Maven::NativeHelpers).to receive(:run_mvnw_wrapper) do |**|
          Dependabot::SharedHelpers.run_shell_command(["mvn", "-o", "validate"])
        end

        expect(updater.update_files(files.find { |file| file.name == "pom.xml" })).not_to be_empty
      end

      context "when Maven 3.9 config contains spaces in an argument" do
        before do
          File.write(File.join(repo_contents_path, ".mvn/maven.config"), "-Dlabel=release candidate\n-q clean\n")
        end

        it "preserves whole lines" do
          config = fetched_files.find { |file| file.name == ".mvn/maven.config" }
          expect(config.content.lines.map(&:strip)).to eq(["-Dlabel=release candidate", "-q clean"])
        end
      end

      context "when the distribution version is unknown" do
        before do
          File.write(
            File.join(repo_contents_path, ".mvn/wrapper/maven-wrapper.properties"),
            "distributionUrl=https://example.com/current.zip\n"
          )
          File.write(File.join(repo_contents_path, ".mvn/maven.config"), "-Dlabel=release candidate\n")
        end

        it "preserves a line as one argument" do
          config = fetched_files.find { |file| file.name == ".mvn/maven.config" }
          expect(config.content.lines.map(&:strip)).to eq(["-Dlabel=release candidate"])
        end
      end

      context "when global settings paths contain redundant segments" do
        before do
          File.write(File.join(repo_contents_path, "settings.xml"), "<settings/>")
        end

        context "when the single-dash global settings option has an inline path" do
          before do
            File.write(
              File.join(repo_contents_path, ".mvn/maven.config"),
              "-global-settings=.mvn/global-settings.xml\n"
            )
            File.write(File.join(repo_contents_path, ".mvn/global-settings.xml"), "<settings/>")
          end

          it "fetches the settings file and keeps the option" do
            files = fetched_files
            config = files.find { |file| file.name == ".mvn/maven.config" }

            expect(files.map(&:name)).to include(".mvn/global-settings.xml")
            expect(config.content).to eq("-global-settings=.mvn/global-settings.xml\n")
          end
        end

        it "normalizes an inline path to the fetched file" do
          File.write(File.join(repo_contents_path, ".mvn/maven.config"), "--global-settings=config/../settings.xml\n")
          files = fetched_files
          config = files.find { |file| file.name == ".mvn/maven.config" }

          expect(files.map(&:name)).to include("settings.xml")
          expect(config.content).to eq("--global-settings=settings.xml\n")
        end

        it "normalizes a separate path to the fetched file" do
          File.write(File.join(repo_contents_path, ".mvn/maven.config"), "--global-settings\nconfig/../settings.xml\n")
          files = fetched_files
          config = files.find { |file| file.name == ".mvn/maven.config" }

          expect(files.map(&:name)).to include("settings.xml")
          expect(config.content).to eq("--global-settings\nsettings.xml\n")
        end
      end

      context "when config lines contain comments and a settings path with spaces" do
        before do
          File.write(
            File.join(repo_contents_path, ".mvn/maven.config"),
            "# Maven settings\n-Drevision=1.0.0\n--global-settings\n.mvn/global settings.xml\n"
          )
          File.write(File.join(repo_contents_path, ".mvn/global settings.xml"), "<settings/>")
        end

        it "fetches the settings path as a single line-based argument" do
          settings = fetched_files.find { |file| file.name == ".mvn/global settings.xml" }

          expect(settings).to be_support_file
        end
      end

      context "when a settings option ends a multi-token line" do
        before do
          File.write(
            File.join(repo_contents_path, ".mvn/wrapper/maven-wrapper.properties"),
            "distributionUrl=https://example.com/apache-maven-3.8.8-bin.zip\n"
          )
          File.write(
            File.join(repo_contents_path, ".mvn/maven.config"),
            "-B --global-settings\n\".mvn/global settings.xml\"\n"
          )
          File.write(File.join(repo_contents_path, ".mvn/global settings.xml"), "<settings/>")
        end

        context "when a Maven 3.8 settings value shares its line with another argument" do
          before do
            File.write(
              File.join(repo_contents_path, ".mvn/wrapper/maven-wrapper.properties"),
              "distributionUrl=https://example.com/apache-maven-3.8.8-bin.zip\n"
            )
            File.write(
              File.join(repo_contents_path, ".mvn/maven.config"),
              "--global-settings\n.mvn/global-settings.xml -Drevision=1.0.0\n"
            )
            File.write(File.join(repo_contents_path, ".mvn/global-settings.xml"), "<settings/>")
          end

          it "splits the settings value from the following property" do
            files = fetched_files
            config = files.find { |file| file.name == ".mvn/maven.config" }

            expect(files.map(&:name)).to include(".mvn/global-settings.xml")
            expect(config.content.lines.map(&:strip)).to eq(
              ["--global-settings", ".mvn/global-settings.xml", "-Drevision=1.0.0"]
            )
          end
        end

        context "when Maven config uses single-dash long file options" do
          before do
            File.write(
              File.join(repo_contents_path, ".mvn/wrapper/maven-wrapper.properties"),
              "distributionUrl=https://example.com/apache-maven-3.8.8-bin.zip\n"
            )
            File.write(
              File.join(repo_contents_path, ".mvn/maven.config"),
              [
                "-settings",
                ".mvn/user-settings.xml",
                "-fpom.xml",
                "-ssettings.xml",
                "-gtglobal.xml",
                "-tfoo.xml",
                "-file",
                ".mvn/alternate-pom.xml",
                "-toolchains",
                ".mvn/toolchains.xml",
                "-T",
                "2",
                "-global-toolchains",
                ".mvn/global-toolchains.xml",
                "-log-file",
                "logs/maven.log",
                "-threads",
                "2",
                "-Drevision=1.0.0",
                ""
              ].join("\n")
            )
          end

          it "removes each unavailable option together with its value" do
            config = fetched_files.find { |file| file.name == ".mvn/maven.config" }
            removed_arguments = %w(
              -settings user-settings.xml -fpom.xml -ssettings.xml -gtglobal.xml -tfoo.xml
              -file alternate-pom.xml -toolchains toolchains.xml
              -global-toolchains global-toolchains.xml -log-file logs/maven.log
            )

            removed_arguments.each do |argument|
              expect(config.content).not_to include(argument)
            end
            expect(config.content.lines.map(&:strip)).to include("-threads", "2", "-T", "-Drevision=1.0.0")
          end
        end

        context "when file options have attached short-form paths" do
          before do
            File.write(
              File.join(repo_contents_path, ".mvn/maven.config"),
              "-fpom.xml\n-ssettings.xml\n-gtglobal.xml\n-tfoo.xml\n-gssettings.xml\n-Drevision=1.0.0\n"
            )
          end

          it "removes options whose attached targets aren't fetched" do
            config = fetched_files.find { |file| file.name == ".mvn/maven.config" }

            attached_options = %w(-fpom.xml -ssettings.xml -gtglobal.xml -tfoo.xml -gssettings.xml)
            attached_options.each { |option| expect(config.content).not_to include(option) }
            expect(config.content).to include("-Drevision=1.0.0")
          end
        end

        it "preserves and fetches the complete settings path on the next line" do
          files = fetched_files
          config = files.find { |file| file.name == ".mvn/maven.config" }

          expect(files.find { |file| file.name == ".mvn/global settings.xml" }).to be_support_file
          expect(config.content.lines.map(&:strip)).to eq(["-B", "--global-settings", ".mvn/global settings.xml"])
        end
      end

      context "when settings are relative to a configured subdirectory" do
        let(:directory) { "/service" }

        before do
          service_dir = File.join(repo_contents_path, "service")
          FileUtils.mkdir_p(service_dir)
          FileUtils.cp_r(File.join(repo_contents_path, ".mvn"), service_dir)
          FileUtils.cp(File.join(repo_contents_path, "pom.xml"), service_dir)
          File.write(
            File.join(service_dir, ".mvn/maven.config"),
            "-Drevision=1.0.0\n--global-settings=../build/settings.xml\n"
          )
          FileUtils.mkdir_p(File.join(repo_contents_path, "build"))
          File.write(File.join(repo_contents_path, "build/settings.xml"), "<settings/>")
        end

        it "fetches settings paths that resolve inside the repository" do
          settings = fetched_files.find { |file| file.name == "../build/settings.xml" }

          expect(settings).to be_support_file
          expect(settings.content).to eq("<settings/>")
        end

        context "when the settings path escapes the repository root" do
          before do
            File.write(
              File.join(repo_contents_path, "service/.mvn/maven.config"),
              "-Drevision=1.0.0\n--global-settings=../../settings.xml\n"
            )
            File.write(File.join(repo_contents_path, "settings.xml"), "<settings/>")
          end

          it "does not fetch the escaped path" do
            expect(fetched_files.map(&:name)).not_to include("../../settings.xml")
          end
        end
      end

      context "when a Maven 3.8 settings line includes another argument" do
        before do
          File.write(
            File.join(repo_contents_path, ".mvn/wrapper/maven-wrapper.properties"),
            "distributionUrl=https://example.com/apache-maven-3.8.8-bin.zip\n"
          )
          File.write(
            File.join(repo_contents_path, ".mvn/maven.config"),
            "--global-settings .mvn/global-settings.xml -Drevision=1.0.0\n"
          )
          File.write(File.join(repo_contents_path, ".mvn/global-settings.xml"), "<settings/>")
        end

        it "keeps the settings reference and unrelated property" do
          files = fetched_files
          config = files.find { |file| file.name == ".mvn/maven.config" }

          expect(files.map(&:name)).to include(".mvn/global-settings.xml")
          expect(config.content.lines.map(&:strip)).to eq(
            ["--global-settings", ".mvn/global-settings.xml", "-Drevision=1.0.0"]
          )
        end
      end

      context "when a normalized settings path starts with a special character" do
        it "keeps a ./ prefix before a comment-like file name" do
          File.write(File.join(repo_contents_path, "#settings.xml"), "<settings/>")
          File.write(
            File.join(repo_contents_path, ".mvn/maven.config"),
            "--global-settings\n./#settings.xml\n"
          )

          config = fetched_files.find { |file| file.name == ".mvn/maven.config" }
          expect(config.content).to eq("--global-settings\n./#settings.xml\n")
        end

        it "keeps a ./ prefix for an inline comment-like file name" do
          File.write(File.join(repo_contents_path, "#settings.xml"), "<settings/>")
          File.write(
            File.join(repo_contents_path, ".mvn/maven.config"),
            "--global-settings=./#settings.xml\n"
          )

          config = fetched_files.find { |file| file.name == ".mvn/maven.config" }
          expect(config.content).to eq("--global-settings=./#settings.xml\n")
        end

        it "keeps a ./ prefix before an option-like file name" do
          File.write(File.join(repo_contents_path, "-settings.xml"), "<settings/>")
          File.write(
            File.join(repo_contents_path, ".mvn/maven.config"),
            "--global-settings\n./-settings.xml\n"
          )

          config = fetched_files.find { |file| file.name == ".mvn/maven.config" }
          expect(config.content).to eq("--global-settings\n./-settings.xml\n")
        end

        it "keeps a ./ prefix for an inline option-like file name" do
          File.write(File.join(repo_contents_path, "-settings.xml"), "<settings/>")
          File.write(
            File.join(repo_contents_path, ".mvn/maven.config"),
            "--global-settings=./-settings.xml\n"
          )

          config = fetched_files.find { |file| file.name == ".mvn/maven.config" }
          expect(config.content).to eq("--global-settings=./-settings.xml\n")
        end
      end

      context "when a child module has its own wrapper" do
        before do
          File.write(
            File.join(repo_contents_path, "pom.xml"),
            "<project><modules><module>child</module></modules></project>"
          )
          FileUtils.mkdir_p(File.join(repo_contents_path, "child"))
          FileUtils.cp_r(File.join(repo_contents_path, ".mvn"), File.join(repo_contents_path, "child"))
          File.write(File.join(repo_contents_path, "child/pom.xml"), "<project></project>")
        end

        it "fetches the configuration for each wrapper" do
          expect(fetched_files.map(&:name)).to include(".mvn/maven.config", "child/.mvn/maven.config")
        end
      end

      context "when a referenced global settings file symlinks outside the repository" do
        it "does not fetch the symlink target" do
          outside_directory = Dir.mktmpdir("outside-maven-settings")
          settings_path = File.join(repo_contents_path, ".mvn/global-settings.xml")
          File.write(File.join(outside_directory, "global-settings.xml"), "<settings/>")
          FileUtils.rm_f(settings_path)
          FileUtils.symlink(File.join(outside_directory, "global-settings.xml"), settings_path)

          expect(fetched_files.map(&:name)).not_to include(".mvn/global-settings.xml")
        ensure
          FileUtils.remove_entry(outside_directory) if outside_directory && File.directory?(outside_directory)
        end
      end

      context "when the referenced global settings file has a symlink loop" do
        it "skips the invalid settings path" do
          settings_path = File.join(repo_contents_path, ".mvn/global-settings.xml")
          FileUtils.rm_f(settings_path)
          FileUtils.symlink("global-settings.xml", settings_path)

          expect { fetched_files }.not_to raise_error
          expect(fetched_files.map(&:name)).not_to include(".mvn/global-settings.xml")
        end
      end

      context "when the referenced global settings path traverses a file" do
        before do
          File.write(
            File.join(repo_contents_path, ".mvn/maven.config"),
            "-Drevision=1.0.0\n--global-settings=file/settings.xml\n"
          )
          File.write(File.join(repo_contents_path, "file"), "not a directory")
        end

        it "skips the invalid settings path" do
          expect { fetched_files }.not_to raise_error
          expect(fetched_files.map(&:name)).not_to include("file/settings.xml")
        end
      end

      context "when the referenced global settings path is a directory" do
        before do
          File.write(
            File.join(repo_contents_path, ".mvn/maven.config"),
            "-Drevision=1.0.0\n--global-settings=settings-directory\n"
          )
          FileUtils.mkdir_p(File.join(repo_contents_path, "settings-directory"))
        end

        it "skips the directory without aborting the fetch" do
          expect { fetched_files }.not_to raise_error
          expect(fetched_files.map(&:name)).not_to include("settings-directory")
        end
      end

      context "when settings paths traverse above a root-directory job" do
        before do
          File.write(
            File.join(repo_contents_path, ".mvn/maven.config"),
            "-Drevision=1.0.0\n--global-settings=../settings.xml\n"
          )
          File.write(File.join(repo_contents_path, "settings.xml"), "<settings/>")
        end

        it "does not fetch a path outside the temporary project" do
          expect(fetched_files.map(&:name)).not_to include("../settings.xml")
        end
      end

      context "when Maven config references an unfetched toolchains file" do
        before do
          File.write(
            File.join(repo_contents_path, ".mvn/maven.config"),
            [
              "-Drevision=1.0.0",
              "--toolchains=.mvn/toolchains.xml",
              "-t",
              ".mvn/toolchains-alias.xml",
              "--global-toolchains=.mvn/global-toolchains.xml",
              "-gt",
              ".mvn/global-toolchains-alias.xml",
              "--file=.mvn/alternate-pom.xml",
              "-f",
              ".mvn/alternate-pom-alias.xml",
              "--global-settings=../../settings.xml",
              "--global-settings=/etc/maven/settings.xml",
              ""
            ].join("\n")
          )
        end

        context "when Maven config references a log file" do
          before do
            File.write(
              File.join(repo_contents_path, ".mvn/wrapper/maven-wrapper.properties"),
              "distributionUrl=https://example.com/apache-maven-3.8.8-bin.zip\n"
            )
            File.write(
              File.join(repo_contents_path, ".mvn/maven.config"),
              [
                "--log-file=logs/maven.log",
                "-l",
                "logs/maven-alias.log",
                "-llogs/attached.log",
                "-Drevision=1.0.0",
                ""
              ].join("\n")
            )
          end

          context "when Maven config has multiple arguments on a line" do
            before do
              File.write(
                File.join(repo_contents_path, ".mvn/maven.config"),
                "-Drevision=1.0.0 -Dlabel=\"release candidate\" -B\n"
              )
            end

            it "writes each argument on its own line" do
              config = fetched_files.find { |file| file.name == ".mvn/maven.config" }

              expect(config.content.lines.map(&:strip)).to eq(
                ["-Drevision=1.0.0", "-Dlabel=release candidate", "-B"]
              )
            end
          end

          context "when inline global settings share a line with another option" do
            before do
              File.write(
                File.join(repo_contents_path, ".mvn/maven.config"),
                "--global-settings=.mvn/global-settings.xml -Drevision=1.0.0\n"
              )
            end

            it "handles each option independently" do
              files = fetched_files
              config = files.find { |file| file.name == ".mvn/maven.config" }

              expect(files.map(&:name)).to include(".mvn/global-settings.xml")
              expect(config.content.lines.map(&:strip)).to eq(
                ["--global-settings=.mvn/global-settings.xml", "-Drevision=1.0.0"]
              )
            end
          end

          context "when a config line contains unmatched double quotes" do
            before do
              File.write(
                File.join(repo_contents_path, ".mvn/maven.config"),
                "-Drevision=1.0.0\n-Drelease.note=\"unterminated value\n-Drelease.note2=it's\n"
              )
            end

            it "does not abort and keeps apostrophes literal" do
              config = fetched_files.find { |file| file.name == ".mvn/maven.config" }

              expect(config.content).to include("-Drelease.note=unterminated value")
              expect(config.content).to include("-Drelease.note2=it's")
            end
          end

          context "when a multi-option line contains a Windows path" do
            before do
              File.write(
                File.join(repo_contents_path, ".mvn/maven.config"),
                "-Dpath=C:\\maven\\settings.xml -B\n"
              )
            end

            it "preserves backslashes in arguments" do
              config = fetched_files.find { |file| file.name == ".mvn/maven.config" }

              expect(config.content.lines.map(&:strip)).to eq(
                ["-Dpath=C:\\maven\\settings.xml", "-B"]
              )
            end
          end

          context "when Maven config includes quiet and no-progress flags" do
            before do
              File.write(
                File.join(repo_contents_path, ".mvn/maven.config"),
                "-q\n--quiet\n-ntp\n--no-transfer-progress\n-B\n-Drevision=1.0.0\n"
              )
            end

            context "when Maven config includes offline mode" do
              before do
                File.write(
                  File.join(repo_contents_path, ".mvn/maven.config"),
                  "-o\n--offline\n-offline\n-fn\n--fail-never\n-Drevision=1.0.0\n"
                )
              end

              it "removes flags that prevent wrapper generation failures and downloads from being observed" do
                config = fetched_files.find { |file| file.name == ".mvn/maven.config" }

                expect(config.content).not_to include("-o", "--offline", "-offline", "-fn", "--fail-never")
                expect(config.content).to include("-Drevision=1.0.0")
              end
            end

            context "when Maven config includes single-dash long progress options" do
              before do
                File.write(
                  File.join(repo_contents_path, ".mvn/maven.config"),
                  "-quiet\n-no-transfer-progress\n-threads\n2\n-Drevision=1.0.0\n"
                )
              end

              it "strips progress options without consuming unrelated long options" do
                config = fetched_files.find { |file| file.name == ".mvn/maven.config" }

                expect(config.content).not_to include("-quiet", "-no-transfer-progress")
                expect(config.content.lines.map(&:strip)).to include("-threads", "2", "-Drevision=1.0.0")
              end
            end

            it "removes flags that hide Maven progress" do
              config = fetched_files.find { |file| file.name == ".mvn/maven.config" }

              expect(config.content).not_to include("-q", "--quiet", "-ntp", "--no-transfer-progress")
              expect(config.content).to include("-B", "-Drevision=1.0.0")
            end
          end

          context "when a quiet flag shares a line with a goal" do
            before do
              File.write(
                File.join(repo_contents_path, ".mvn/wrapper/maven-wrapper.properties"),
                "distributionUrl=https://example.com/apache-maven-3.8.8-bin.zip\n"
              )
              File.write(File.join(repo_contents_path, ".mvn/maven.config"), "-q clean\n")
            end

            it "removes the quiet flag and keeps the goal" do
              config = fetched_files.find { |file| file.name == ".mvn/maven.config" }

              expect(config.content.lines.map(&:strip)).to eq(["clean"])
            end
          end

          context "when a configured global settings file is excluded" do
            before do
              File.write(
                File.join(repo_contents_path, ".mvn/maven.config"),
                "--global-settings=.mvn/global-settings.xml\n-Drevision=1.0.0\n"
              )
              file_fetcher_instance.exclude_paths = [".mvn/global-settings.xml"]
            end

            it "removes the settings reference when its file is excluded" do
              files = fetched_files
              config = files.find { |file| file.name == ".mvn/maven.config" }

              expect(files.map(&:name)).not_to include(".mvn/global-settings.xml")
              expect(config.content).not_to include("--global-settings")
              expect(config.content).to include("-Drevision=1.0.0")
            end
          end

          it "removes log file options from the copied config" do
            config = fetched_files.find { |file| file.name == ".mvn/maven.config" }

            expect(config.content).not_to include("--log-file", "logs/", "-l")
            expect(config.content).to include("-Drevision=1.0.0")
          end
        end

        context "when Maven config has file options with comments and attached values" do
          before do
            File.write(
              File.join(repo_contents_path, ".mvn/maven.config"),
              [
                "-Drevision=1.0.0", "--global-settings", "# comment", "",
                ".mvn/global-settings.xml", "--settings=.mvn/settings.xml",
                "-s", "# comment", ".mvn/user-settings.xml",
                "--settings", ".mvn/settings2.xml", "-s.mvn/settings3.xml",
                "-f.mvn/pom.xml", "-t.mvn/toolchains.xml",
                "-gt.mvn/global-toolchains.xml", "-f", "# comment", ".mvn/other.xml",
                "--global-settings", "-Dnext=value", "-fae", "-ff", "-fn", ""
              ].join("\n")
            )
          end

          it "retains valid settings and unrelated flags while removing unavailable file inputs" do
            files = fetched_files
            config = files.find { |file| file.name == ".mvn/maven.config" }.content
            removed_options = [
              "--settings", "-s\n", "-s.mvn", "user-settings.xml", "-f.mvn", "-t.mvn", "-gt.mvn",
              ".mvn/other.xml", "-fn"
            ]

            expect(files.map(&:name)).to include(".mvn/global-settings.xml")
            expect(config.lines.map(&:strip)).to include(
              "--global-settings", ".mvn/global-settings.xml", "-Dnext=value", "-fae", "-ff"
            )
            expect(config).not_to include(*removed_options)
            expect(config.scan("--global-settings").length).to eq(1)
          end
        end

        it "removes options whose referenced inputs cannot be materialized" do
          config = fetched_files.find { |file| file.name == ".mvn/maven.config" }

          expect(config.content).not_to include("--toolchains")
          expect(config.content).not_to include("-t")
          expect(config.content).not_to include("--global-toolchains")
          expect(config.content).not_to include("-gt")
          expect(config.content).not_to include("--file")
          expect(config.content).not_to include("-f")
          expect(config.content).not_to include("--global-settings")
          expect(config.content).to include("-Drevision=1.0.0")
        end
      end

      context "when the Maven config file symlinks outside the repository" do
        it "does not fetch the symlink target" do
          outside_directory = Dir.mktmpdir("outside-maven-config")
          config_path = File.join(repo_contents_path, ".mvn/maven.config")
          File.write(File.join(outside_directory, "maven.config"), "-Drevision=1.0.0\n")
          FileUtils.rm_f(config_path)
          FileUtils.symlink(File.join(outside_directory, "maven.config"), config_path)

          expect(fetched_files.map(&:name)).not_to include(".mvn/maven.config")
        ensure
          FileUtils.remove_entry(outside_directory) if outside_directory && File.directory?(outside_directory)
        end
      end
    end

    context "with a module that is a directory whose name ends in .xml" do
      # Reading the directory would raise Errno::EISDIR if it were mistaken for
      # a pom file - this exercises the cloned-mode recovery path.
      it "reads the pom from inside the .xml-suffixed directory" do
        expect(fetched_files.map(&:name))
          .to match_array(%w(pom.xml com.example.xml/pom.xml))
      end
    end

    context "with an .xml-named directory that has no pom.xml inside it" do
      let(:repo_contents_path) { build_tmp_repo("xml_directory_module_no_pom") }

      # Reading the directory raises Errno::EISDIR, which must surface as a
      # clean DependencyFileNotFound rather than crash the job.
      it "raises a Dependabot::DependencyFileNotFound error" do
        expect { fetched_files }
          .to raise_error(Dependabot::DependencyFileNotFound) do |error|
            expect(error.file_path).to eq("/com.example.xml/pom.xml")
          end
      end
    end
  end
end
