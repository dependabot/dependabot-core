# typed: false
# Sorbet cannot resolve the child-context target_requirements fixture. https://srb.help/7003
# frozen_string_literal: true

require "spec_helper"
require "base64"
require "dependabot/dependency"
require "dependabot/gradle/file_updater"

RSpec.describe Dependabot::Gradle::FileUpdater::WrapperUpdater do
  subject(:command_args) do
    Dependabot::Gradle::FileUpdater::Wrapper::CommandBuilder.new(
      requirements: target_requirements,
      original_properties: nil,
      gradle_version: nil
    ).build
  end

  let(:updater) do
    described_class.new(
      dependency_files: dependency_files,
      dependency: dependency
    )
  end
  let(:dependency_files) { [] }

  let(:dependency) do
    Dependabot::Dependency.new(
      name: "gradle-wrapper",
      version: "9.0.0",
      requirements: [
        {
          file: "gradle/wrapper/gradle-wrapper.properties",
          requirement: "9.0.0",
          groups: [],
          source: {
            type: "gradle-distribution",
            url: "https://services.gradle.org/distributions/gradle-9.0.0-bin.zip",
            property: "distributionUrl"
          }
        },
        {
          file: "subproject/gradle/wrapper/gradle-wrapper.properties",
          requirement: "9.0.0",
          groups: [],
          source: {
            type: "gradle-distribution",
            url: "https://services.gradle.org/distributions/gradle-9.0.0-all.zip",
            property: "distributionUrl"
          }
        },
        {
          file: "subproject/gradle/wrapper/gradle-wrapper.properties",
          requirement: "f759b8dd5204e2e3fa4ca3e73f452f087153cf81bac9561eeb854229cc2c5365",
          groups: [],
          source: {
            type: "gradle-distribution",
            url: "https://services.gradle.org/distributions/gradle-9.0.0-all.zip.sha256",
            property: "distributionSha256Sum"
          }
        }
      ],
      package_manager: "gradle"
    )
  end

  context "when the current wrapper file has no checksum requirement" do
    let(:target_requirements) do
      dependency.requirements.select do |req|
        req[:file] == "gradle/wrapper/gradle-wrapper.properties"
      end
    end

    it "does not crash and does not include a checksum argument from another wrapper file" do
      expect(command_args).not_to include("--gradle-distribution-sha256-sum")
      expect(command_args).to include("--distribution-type", "bin")
    end
  end

  describe "#local_wrapper_files" do
    subject(:local_wrapper_file_names) do
      updater.send(:local_wrapper_files, build_file).map(&:name)
    end

    let(:build_file) do
      Dependabot::DependencyFile.new(
        name: "gradle/wrapper/gradle-wrapper.properties",
        content: "",
        directory: "/test-project"
      )
    end
    let(:dependency_files) do
      [
        Dependabot::DependencyFile.new(
          name: "gradle/wrapper/gradle-wrapper.properties",
          content: "",
          directory: "/test-project"
        ),
        Dependabot::DependencyFile.new(
          name: "gradle/wrapper/gradle-wrapper.jar",
          content: Base64.encode64("root jar"),
          directory: "/test-project",
          content_encoding: Dependabot::DependencyFile::ContentEncoding::BASE64
        ),
        Dependabot::DependencyFile.new(
          name: "../buildLogic/gradle/wrapper/gradle-wrapper.jar",
          content: Base64.encode64("included build jar"),
          directory: "/test-project",
          content_encoding: Dependabot::DependencyFile::ContentEncoding::BASE64
        ),
        Dependabot::DependencyFile.new(
          name: "../buildLogic/gradle/wrapper/gradle-wrapper.properties",
          content: "",
          directory: "/test-project"
        )
      ]
    end

    it "only includes wrapper files from the build root being updated" do
      expect(local_wrapper_file_names).to contain_exactly(
        "gradle/wrapper/gradle-wrapper.properties",
        "gradle/wrapper/gradle-wrapper.jar"
      )
    end

    context "when updating an included build" do
      let(:build_file) do
        Dependabot::DependencyFile.new(
          name: "../buildLogic/gradle/wrapper/gradle-wrapper.properties",
          content: "",
          directory: "/test-project"
        )
      end

      it "only includes wrapper files from the included build root" do
        expect(local_wrapper_file_names).to contain_exactly(
          "../buildLogic/gradle/wrapper/gradle-wrapper.jar",
          "../buildLogic/gradle/wrapper/gradle-wrapper.properties"
        )
      end
    end
  end

  describe "binary wrapper file handling" do
    let(:raw_jar_content) { "PK\x03\x04binary jar content".b }
    let(:updated_raw_jar_content) { "PK\x03\x04updated binary jar content".b }
    let(:jar_file) do
      Dependabot::DependencyFile.new(
        name: "gradle/wrapper/gradle-wrapper.jar",
        content: Base64.encode64(raw_jar_content),
        content_encoding: Dependabot::DependencyFile::ContentEncoding::BASE64
      )
    end
    let(:dependency_files) { [jar_file] }

    it "writes decoded binary content to the temporary directory" do
      Dir.mktmpdir do |temp_dir|
        updater.send(:populate_temp_directory, temp_dir)

        expect(File.binread(File.join(temp_dir, "gradle/wrapper/gradle-wrapper.jar")))
          .to eq(raw_jar_content)
      end
    end

    it "stores updated binary content as base64 encoded dependency file content" do
      Dir.mktmpdir do |temp_dir|
        wrapper_path = File.join(temp_dir, "gradle/wrapper/gradle-wrapper.jar")
        FileUtils.mkdir_p(File.dirname(wrapper_path))
        File.binwrite(wrapper_path, updated_raw_jar_content)

        updated_files = [jar_file]
        updater.send(:update_files_content, temp_dir, [jar_file], updated_files)

        expect(updated_files.first.content).to eq(Base64.encode64(updated_raw_jar_content))
        expect(updated_files.first.decoded_content).to eq(updated_raw_jar_content)
      end
    end
  end

  describe "wrapper file modes" do
    it "does not backfill mode for an unchanged ordinary wrapper file" do
      properties_file = Dependabot::DependencyFile.new(
        name: "gradle/wrapper/gradle-wrapper.properties",
        content: "distributionUrl=https\\://services.gradle.org/distributions/gradle-8.14.2-bin.zip\n"
      )
      Dir.mktmpdir("dependabot-gradle-repo") do |repo_dir|
        repository_properties = File.join(repo_dir, properties_file.name)
        FileUtils.mkdir_p(File.dirname(repository_properties))
        File.write(repository_properties, properties_file.content)
        File.chmod(0o755, repository_properties)

        Dir.mktmpdir("dependabot-gradle-temp") do |temp_dir|
          allow(Dependabot::SharedHelpers).to receive(:in_a_temporary_directory)
            .and_yield(Pathname.new(temp_dir))
          allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |command, **|
            "Gradle 8.0\n\nBuild time: 2023-01-01" if command == "gradle --version"
          end
          updater = described_class.new(
            dependency_files: [properties_file],
            dependency: dependency,
            repo_contents_path: repo_dir
          )
          updated_file = updater.update_files(properties_file).find { |file| file.name == properties_file.name }

          expect(updated_file.mode).to be_nil
          expect(updated_file).to eq(properties_file)
        end
      end
    end

    it "does not backfill mode for a changed ordinary wrapper file" do
      properties_file = Dependabot::DependencyFile.new(
        name: "gradle/wrapper/gradle-wrapper.properties",
        content: "distributionUrl=https\\://services.gradle.org/distributions/gradle-8.14.2-bin.zip\n"
      )
      Dir.mktmpdir("dependabot-gradle-repo") do |repo_dir|
        repository_properties = File.join(repo_dir, properties_file.name)
        FileUtils.mkdir_p(File.dirname(repository_properties))
        File.write(repository_properties, properties_file.content)
        File.chmod(0o755, repository_properties)

        Dir.mktmpdir("dependabot-gradle-temp") do |temp_dir|
          allow(Dependabot::SharedHelpers).to receive(:in_a_temporary_directory)
            .and_yield(Pathname.new(temp_dir))
          allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |command, cwd:, **|
            next "Gradle 8.0\n\nBuild time: 2023-01-01" if command == "gradle --version"

            File.write(
              File.join(cwd, properties_file.name),
              "distributionUrl=https\\://services.gradle.org/distributions/gradle-9.0.0-bin.zip\n"
            )
            ""
          end
          updater = described_class.new(
            dependency_files: [properties_file],
            dependency: dependency,
            repo_contents_path: repo_dir
          )
          updated_file = updater.update_files(properties_file).find { |file| file.name == properties_file.name }

          expect(updated_file.content).to include("gradle-9.0.0-bin.zip")
          expect(updated_file.mode).to be_nil
        end
      end
    end
  end

  describe "#update_files reconciliation" do
    subject(:updated_properties) do
      updater.update_files(properties_file)
             .find { |f| f.name == "gradle/wrapper/gradle-wrapper.properties" }
             &.content
    end

    let(:dependency_files) { [properties_file] }
    let(:properties_file) do
      Dependabot::DependencyFile.new(
        name: "gradle/wrapper/gradle-wrapper.properties",
        content: original_properties,
        directory: "/"
      )
    end

    let(:original_properties) do
      <<~PROPS
        # Keep my settings - managed by the platform team
        distributionBase=GRADLE_USER_HOME
        distributionPath=wrapper/dists
        distributionUrl=https\\://services.gradle.org/distributions/gradle-8.14.2-bin.zip
        networkTimeout=30000
        retries=3
        retryBackOffMs=1000
        validateDistributionUrl=true
        zipStoreBase=GRADLE_USER_HOME
        zipStorePath=wrapper/dists
        myCompany.customKey=keep-me
      PROPS
    end

    let(:dependency) do
      Dependabot::Dependency.new(
        name: "gradle-wrapper",
        version: "9.0.0",
        requirements: [{
          file: "gradle/wrapper/gradle-wrapper.properties",
          requirement: "9.0.0",
          groups: [],
          source: {
            type: "gradle-distribution",
            url: "https\\://services.gradle.org/distributions/gradle-9.0.0-bin.zip",
            property: "distributionUrl"
          }
        }],
        package_manager: "gradle"
      )
    end

    # Simulate Gradle's wrapper task regenerating the file from hardcoded defaults
    # (https://github.com/gradle/gradle/issues/36172): comments, ordering, custom keys and
    # user-customized values are all lost, recognized keys reset to defaults.
    before do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |command, cwd:, **|
        distribution_url =
          if command.include?("--gradle-distribution-url")
            dependency.requirements.first.dig(:source, :url)
          else
            "https://services.gradle.org/distributions/gradle-#{dependency.version}-bin.zip"
          end
        escaped_distribution_url = distribution_url.gsub("\\") { "\\\\" }.gsub(":", "\\:")

        File.write(
          File.join(cwd, "gradle/wrapper/gradle-wrapper.properties"),
          <<~DEFAULTS
            distributionBase=GRADLE_USER_HOME
            distributionPath=wrapper/dists
            distributionUrl=#{escaped_distribution_url}
            networkTimeout=10000
            retries=0
            retryBackOffMs=500
            validateDistributionUrl=false
            zipStoreBase=GRADLE_USER_HOME
            zipStorePath=wrapper/dists
          DEFAULTS
        )
        ""
      end
    end

    it "updates the distribution URL to the target version" do
      expect(updated_properties)
        .to include("distributionUrl=https\\://services.gradle.org/distributions/gradle-9.0.0-bin.zip")
      expect(updated_properties).not_to include("gradle-8.14.2-bin.zip")
    end

    it "restores user values reset by the wrapper task (#15312)" do
      expect(updated_properties).to include("retries=3")
      expect(updated_properties).to include("retryBackOffMs=1000")
      expect(updated_properties).to include("networkTimeout=30000")
      expect(updated_properties).to include("validateDistributionUrl=true")
    end

    it "preserves comments, custom keys and structural keys" do
      expect(updated_properties).to include("# Keep my settings - managed by the platform team")
      expect(updated_properties).to include("myCompany.customKey=keep-me")
      expect(updated_properties).to include("distributionBase=GRADLE_USER_HOME")
      expect(updated_properties).to include("zipStorePath=wrapper/dists")
    end

    it "preserves the original key ordering" do
      expect(updated_properties.index("networkTimeout"))
        .to be < updated_properties.index("validateDistributionUrl")
      expect(updated_properties.index("# Keep my settings")).to eq(0)
    end

    context "with a custom distribution URL" do
      let(:original_properties) do
        <<~PROPS
          distributionUrl=https\\://jfrog.example.com/artifactory/gradle/distributions/gradle-9.4.1-bin.zip
        PROPS
      end

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "gradle-wrapper",
          version: "9.6.0",
          requirements: [{
            file: "gradle/wrapper/gradle-wrapper.properties",
            requirement: "9.6.0",
            groups: [],
            source: {
              type: "gradle-distribution",
              url: "https://jfrog.example.com/artifactory/gradle/distributions/gradle-9.6.0-bin.zip",
              property: "distributionUrl"
            }
          }],
          package_manager: "gradle"
        )
      end

      it "preserves the custom distribution URL" do
        expect(updated_properties).to include(
          "distributionUrl=https\\://jfrog.example.com/artifactory/gradle/distributions/gradle-9.6.0-bin.zip"
        )
      end
    end

    context "with a backslash in the custom distribution URL" do
      let(:original_properties) do
        <<~PROPS
          distributionUrl=https\\://mirror.example.com/gradle-9.4.1-bin.zip?path=folder\\\\artifact
        PROPS
      end

      let(:dependency) do
        Dependabot::Dependency.new(
          name: "gradle-wrapper",
          version: "9.6.0",
          requirements: [{
            file: "gradle/wrapper/gradle-wrapper.properties",
            requirement: "9.6.0",
            groups: [],
            source: {
              type: "gradle-distribution",
              url: "https://mirror.example.com/gradle-9.6.0-bin.zip?path=folder\\artifact",
              property: "distributionUrl"
            }
          }],
          package_manager: "gradle"
        )
      end

      it "escapes the backslash in the regenerated properties" do
        expect(updated_properties).to include(
          "distributionUrl=https\\://mirror.example.com/gradle-9.6.0-bin.zip?path=folder\\\\artifact"
        )
      end
    end
  end

  describe "#update_files with a wrapper symlink" do
    let(:original_properties) do
      "distributionUrl=https\\://services.gradle.org/distributions/gradle-8.14.2-bin.zip\n"
    end
    let(:updated_properties) do
      "distributionUrl=https\\://services.gradle.org/distributions/gradle-9.0.0-bin.zip\n"
    end
    let(:original_jar) { "original wrapper jar".b }
    let(:updated_jar) { "updated wrapper jar".b }
    let(:root_properties_file) do
      Dependabot::DependencyFile.new(
        name: "gradle/wrapper/gradle-wrapper.properties",
        content: original_properties,
        mode: Dependabot::DependencyFile::Mode::FILE
      )
    end
    let(:root_jar_file) do
      Dependabot::DependencyFile.new(
        name: "gradle/wrapper/gradle-wrapper.jar",
        content: Base64.encode64(original_jar),
        content_encoding: Dependabot::DependencyFile::ContentEncoding::BASE64
      )
    end
    let(:alias_properties_file) do
      Dependabot::DependencyFile.new(
        name: "somewhereElse/gradle/wrapper/gradle-wrapper.properties",
        content: original_properties,
        type: "symlink",
        symlink_target: "gradle/wrapper/gradle-wrapper.properties"
      )
    end
    let(:alias_jar_file) do
      Dependabot::DependencyFile.new(
        name: "somewhereElse/gradle/wrapper/gradle-wrapper.jar",
        content: Base64.encode64(original_jar),
        content_encoding: Dependabot::DependencyFile::ContentEncoding::BASE64,
        type: "symlink",
        symlink_target: "gradle/wrapper/gradle-wrapper.jar"
      )
    end
    let(:dependency_files) do
      [root_properties_file, root_jar_file, alias_properties_file, alias_jar_file]
    end
    let(:dependency) do
      Dependabot::Dependency.new(
        name: "gradle-wrapper",
        version: "9.0.0",
        requirements: [{
          file: alias_properties_file.name,
          requirement: "9.0.0",
          groups: [],
          source: {
            type: "gradle-distribution",
            url: "https://services.gradle.org/distributions/gradle-9.0.0-bin.zip",
            property: "distributionUrl"
          }
        }],
        package_manager: "gradle"
      )
    end
    let(:direct_wrapper_dependency) do
      Dependabot::Dependency.new(
        name: dependency.name,
        version: dependency.version,
        requirements: [
          dependency.requirements.first.merge(file: "gradle/wrapper/gradle-wrapper.properties")
        ],
        package_manager: dependency.package_manager
      )
    end

    it "updates the real wrapper files and preserves symlink aliases" do
      observed_symlinks = []
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |command, cwd:, **|
        next "Gradle 8.0\n\nBuild time: 2023-01-01" if command == "gradle --version"

        properties_path = File.join(cwd, "gradle/wrapper/gradle-wrapper.properties")
        jar_path = File.join(cwd, "gradle/wrapper/gradle-wrapper.jar")
        observed_symlinks << [File.symlink?(properties_path), File.symlink?(jar_path)]
        File.write(properties_path, updated_properties)
        File.binwrite(jar_path, updated_jar)
        ""
      end

      updated_files = updater.update_files(alias_properties_file)

      expect(observed_symlinks).to eq([[true, true]])
      expect(updated_files.find { |file| file.name == root_properties_file.name }.content)
        .to eq(updated_properties)
      expect(updated_files.find { |file| file.name == root_jar_file.name }.decoded_content)
        .to eq(updated_jar)
      expect(updated_files.find { |file| file.name == alias_properties_file.name })
        .to eq(alias_properties_file)
      expect(updated_files.find { |file| file.name == alias_jar_file.name })
        .to eq(alias_jar_file)
      expect(updated_files.find { |file| file.name == root_properties_file.name }.mode)
        .to eq(Dependabot::DependencyFile::Mode::FILE)
    end

    it "does not return a modified symlink alias alongside its real target" do
      pre_updated_alias = alias_properties_file.dup
      pre_updated_alias.content = updated_properties
      unrelated_alias = Dependabot::DependencyFile.new(
        name: "anotherProject/gradle/wrapper/gradle-wrapper.properties",
        content: original_properties,
        type: "symlink",
        symlink_target: "wrapper-data/shared.properties"
      )
      files = [root_properties_file, root_jar_file, pre_updated_alias, alias_jar_file, unrelated_alias]
      updater = described_class.new(dependency_files: files, dependency: dependency)

      allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |command, cwd:, **|
        next "Gradle 8.0\n\nBuild time: 2023-01-01" if command == "gradle --version"

        File.write(File.join(cwd, "gradle/wrapper/gradle-wrapper.properties"), updated_properties)
        ""
      end

      updated_files = updater.update_files(pre_updated_alias)

      expect(updated_files.find { |file| file.name == root_properties_file.name }.content)
        .to eq(updated_properties)
      expect(updated_files.find { |file| file.name == alias_properties_file.name }.content)
        .to eq(original_properties)
      expect(updated_files.map(&:name)).not_to include("wrapper-data/shared.properties")
    end

    it "resolves cloned symlink targets relative to the alias directory" do
      cloned_alias = Dependabot::DependencyFile.new(
        name: alias_properties_file.name,
        content: original_properties,
        type: "symlink",
        symlink_target: "../../../gradle/wrapper/gradle-wrapper.properties"
      )
      files = [root_properties_file, cloned_alias]
      updater = described_class.new(
        dependency_files: files,
        dependency: dependency,
        repo_contents_path: "/cloned-repository"
      )

      observed_symlink_targets = []
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |command, cwd:, **|
        next "Gradle 8.0\n\nBuild time: 2023-01-01" if command == "gradle --version"

        alias_path = File.join(cwd, "gradle/wrapper/gradle-wrapper.properties")
        observed_symlink_targets << File.realpath(alias_path)
        File.write(alias_path, updated_properties)
        ""
      end

      updated_files = updater.update_files(cloned_alias)

      expect(observed_symlink_targets).to all(end_with("/gradle/wrapper/gradle-wrapper.properties"))
      expect(updated_files.find { |file| file.name == root_properties_file.name }.content)
        .to eq(updated_properties)
    end

    it "adds a missing target file when only a wrapper symlink was fetched" do
      alias_only_file = Dependabot::DependencyFile.new(
        name: alias_properties_file.name,
        content: original_properties,
        type: "symlink",
        symlink_target: "../../../gradle/wrapper/shared.properties"
      )
      alias_only_jar = Dependabot::DependencyFile.new(
        name: "somewhereElse/gradle/wrapper/gradle-wrapper.jar",
        content: original_properties,
        type: "symlink",
        symlink_target: "../../../gradle/wrapper/shared.properties"
      )
      updater = described_class.new(
        dependency_files: [alias_only_file, alias_only_jar],
        dependency: dependency,
        repo_contents_path: "/cloned-repository"
      )

      allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |command, cwd:, **|
        next "Gradle 8.0\n\nBuild time: 2023-01-01" if command == "gradle --version"

        File.write(File.join(cwd, "gradle/wrapper/gradle-wrapper.properties"), updated_properties)
        ""
      end

      updated_files = updater.update_files(alias_only_file)
      target_file = updated_files.find { |file| file.name == "gradle/wrapper/shared.properties" }

      expect(target_file).not_to be_nil
      expect(target_file.type).to eq("file")
      expect(target_file.content).to eq(updated_properties)
      expect(target_file.content_encoding).to eq(Dependabot::DependencyFile::ContentEncoding::UTF_8)
    end

    it "does not return a synthesized target when its content is unchanged" do
      alias_only_file = Dependabot::DependencyFile.new(
        name: alias_properties_file.name,
        content: original_properties,
        type: "symlink",
        symlink_target: "../../../gradle/wrapper/shared.properties"
      )
      alias_only_jar = Dependabot::DependencyFile.new(
        name: "somewhereElse/gradle/wrapper/gradle-wrapper.jar",
        content: original_properties,
        type: "symlink",
        symlink_target: "../../../gradle/wrapper/shared.properties"
      )
      updater = described_class.new(
        dependency_files: [alias_only_file, alias_only_jar],
        dependency: dependency,
        repo_contents_path: "/cloned-repository"
      )

      allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |command, **|
        "Gradle 8.0\n\nBuild time: 2023-01-01" if command == "gradle --version"
      end

      updated_files = updater.update_files(alias_only_file)

      expect(updated_files.map(&:name)).not_to include("gradle/wrapper/shared.properties")
    end

    it "does not resolve unrelated executable symlink targets" do
      alias_only_file = Dependabot::DependencyFile.new(
        name: alias_properties_file.name,
        content: original_properties,
        type: "symlink",
        symlink_target: "../../../gradle/wrapper/shared.properties"
      )
      unrelated_alias = Dependabot::DependencyFile.new(
        name: "anotherProject/scripts/tool.sh",
        content: "#!/bin/sh\n",
        mode: Dependabot::DependencyFile::Mode::EXECUTABLE,
        type: "symlink",
        symlink_target: "/outside/repository/gradlew"
      )
      updater = described_class.new(
        dependency_files: [alias_only_file, unrelated_alias],
        dependency: dependency,
        repo_contents_path: "/cloned-repository"
      )

      allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |command, cwd:, **|
        next "Gradle 8.0\n\nBuild time: 2023-01-01" if command == "gradle --version"

        File.write(File.join(cwd, "gradle/wrapper/gradle-wrapper.properties"), updated_properties)
        ""
      end

      updated_files = updater.update_files(alias_only_file)

      expect(updated_files.map(&:name)).to include("gradle/wrapper/shared.properties")
    end

    it "preserves the executable mode when synthesizing a missing gradlew target" do
      executable_alias = Dependabot::DependencyFile.new(
        name: "gradlew",
        content: "#!/bin/sh\n",
        mode: Dependabot::DependencyFile::Mode::EXECUTABLE,
        type: "symlink",
        symlink_target: "scripts/gradlew"
      )
      properties_file = Dependabot::DependencyFile.new(
        name: "gradle/wrapper/gradle-wrapper.properties",
        content: original_properties,
        directory: "/"
      )
      wrapper_dependency = Dependabot::Dependency.new(
        name: "gradle-wrapper",
        version: "9.0.0",
        requirements: [{
          file: properties_file.name,
          requirement: "9.0.0",
          groups: [],
          source: {
            type: "gradle-distribution",
            url: "https://services.gradle.org/distributions/gradle-9.0.0-bin.zip",
            property: "distributionUrl"
          }
        }],
        package_manager: "gradle"
      )
      updater = described_class.new(
        dependency_files: [properties_file, executable_alias],
        dependency: wrapper_dependency
      )

      allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |command, cwd:, **|
        next "Gradle 8.0\n\nBuild time: 2023-01-01" if command == "gradle --version"

        File.write(File.join(cwd, "gradle/wrapper/gradle-wrapper.properties"), updated_properties)
        File.write(File.join(cwd, "scripts/gradlew"), "#!/bin/sh\necho updated\n")
        ""
      end

      target_file = updater.update_files(properties_file).find { |file| file.name == "scripts/gradlew" }

      expect(target_file).not_to be_nil
      expect(target_file.mode).to eq(Dependabot::DependencyFile::Mode::EXECUTABLE)
    end

    it "preserves the executable mode when updating an existing target" do
      executable_alias = Dependabot::DependencyFile.new(
        name: "gradlew",
        content: "#!/bin/sh\n",
        mode: Dependabot::DependencyFile::Mode::EXECUTABLE,
        type: "symlink",
        symlink_target: "scripts/gradlew"
      )
      non_executable_alias = Dependabot::DependencyFile.new(
        name: "gradlew.bat",
        content: "#!/bin/sh\n",
        mode: Dependabot::DependencyFile::Mode::FILE,
        type: "symlink",
        symlink_target: "scripts/gradlew"
      )
      target_file = Dependabot::DependencyFile.new(
        name: "scripts/gradlew",
        content: "#!/bin/sh\n",
        mode: Dependabot::DependencyFile::Mode::FILE
      )
      properties_file = Dependabot::DependencyFile.new(
        name: "gradle/wrapper/gradle-wrapper.properties",
        content: original_properties,
        directory: "/"
      )
      wrapper_dependency = Dependabot::Dependency.new(
        name: "gradle-wrapper",
        version: "9.0.0",
        requirements: [{
          file: properties_file.name,
          requirement: "9.0.0",
          groups: [],
          source: {
            type: "gradle-distribution",
            url: "https://services.gradle.org/distributions/gradle-9.0.0-bin.zip",
            property: "distributionUrl"
          }
        }],
        package_manager: "gradle"
      )
      Dir.mktmpdir("dependabot-gradle-repo") do |repo_dir|
        repository_script = File.join(repo_dir, target_file.name)
        FileUtils.mkdir_p(File.dirname(repository_script))
        File.write(repository_script, target_file.content)
        File.chmod(0o644, repository_script)

        updater = described_class.new(
          dependency_files: [properties_file, target_file, non_executable_alias, executable_alias],
          dependency: wrapper_dependency,
          repo_contents_path: repo_dir
        )

        allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |command, cwd:, **|
          next "Gradle 8.0\n\nBuild time: 2023-01-01" if command == "gradle --version"

          File.write(File.join(cwd, "gradle/wrapper/gradle-wrapper.properties"), updated_properties)
          File.write(File.join(cwd, "scripts/gradlew"), "#!/bin/sh\necho updated\n")
          ""
        end

        updated_target = updater.update_files(properties_file).find { |file| file.name == target_file.name }

        expect(updated_target.mode).to eq(Dependabot::DependencyFile::Mode::EXECUTABLE)
      end
    end

    it "preserves executable mode when a real wrapper target precedes its alias" do
      properties_file = Dependabot::DependencyFile.new(
        name: "gradle/wrapper/gradle-wrapper.properties",
        content: original_properties
      )
      target_file = Dependabot::DependencyFile.new(
        name: "gradlew",
        content: "#!/bin/sh\n",
        mode: Dependabot::DependencyFile::Mode::FILE
      )
      executable_alias = Dependabot::DependencyFile.new(
        name: "gradlew.bat",
        content: "#!/bin/sh\n",
        mode: Dependabot::DependencyFile::Mode::EXECUTABLE,
        type: "symlink",
        symlink_target: "gradlew"
      )
      updater = described_class.new(
        dependency_files: [properties_file, target_file, executable_alias],
        dependency: direct_wrapper_dependency
      )

      allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |command, cwd:, **|
        next "Gradle 8.0\n\nBuild time: 2023-01-01" if command == "gradle --version"

        File.write(File.join(cwd, properties_file.name), updated_properties)
        File.write(File.join(cwd, "gradlew"), "#!/bin/sh\necho updated\n")
        ""
      end

      updated_target = updater.update_files(properties_file).find { |file| file.name == target_file.name }

      expect(updated_target.mode).to eq(Dependabot::DependencyFile::Mode::EXECUTABLE)
    end
  end

  describe "#update_files version gating when gradlew is missing" do
    subject(:run_files) { updater.update_files(properties_file) }

    let(:dependency_files) { [properties_file] }
    let(:properties_file) do
      Dependabot::DependencyFile.new(
        name: "gradle/wrapper/gradle-wrapper.properties",
        content: <<~PROPS,
          distributionUrl=https\\://services.gradle.org/distributions/gradle-9.5.0-bin.zip
          retries=3
        PROPS
        directory: "/"
      )
    end

    let(:dependency) do
      Dependabot::Dependency.new(
        name: "gradle-wrapper",
        version: "9.6.0",
        requirements: [{
          file: "gradle/wrapper/gradle-wrapper.properties",
          requirement: "9.6.0",
          groups: [],
          source: {
            type: "gradle-distribution",
            url: "https\\://services.gradle.org/distributions/gradle-9.6.0-bin.zip",
            property: "distributionUrl"
          }
        }],
        package_manager: "gradle"
      )
    end

    let(:captured_commands) { [] }

    # No `gradlew` script is present, so the wrapper task runs under system Gradle. The system
    # Gradle here is 8.0 (older than the 9.5.0 wrapper), which does not support `--retries`.
    before do
      allow(Dependabot::SharedHelpers).to receive(:run_shell_command) do |command, cwd:, **|
        captured_commands << command
        next "Gradle 8.0\n\nBuild time: 2023-01-01" if command == "gradle --version"

        File.write(File.join(cwd, "gradle/wrapper/gradle-wrapper.properties"), properties_file.content)
        ""
      end
    end

    it "detects the system Gradle version before building the wrapper command" do
      run_files
      expect(captured_commands).to include("gradle --version")
    end

    it "gates flags on the system Gradle version, not the wrapper distributionUrl version" do
      run_files
      wrapper_command = captured_commands.find { |c| c.include?("wrapper") }
      # System Gradle 8.0 predates `--retries` (9.5.0), so it must not be forwarded even though the
      # wrapper's distributionUrl (9.5.0) would support it.
      expect(wrapper_command).not_to include("--retries")
      expect(wrapper_command).to start_with("gradle ")
    end
  end
end
