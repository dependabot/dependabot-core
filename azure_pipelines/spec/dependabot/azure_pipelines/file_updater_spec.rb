# typed: false
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_file"
require "dependabot/azure_pipelines"
require_common_spec "file_updaters/shared_examples_for_file_updaters"

RSpec.describe Dependabot::AzurePipelines::FileUpdater do
  subject(:updater) do
    described_class.new(
      dependencies: dependencies,
      dependency_files: dependency_files,
      credentials: credentials
    )
  end

  let(:credentials) do
    [Dependabot::Credential.new(
      "type" => "git_source",
      "host" => "github.com",
      "username" => "x-access-token",
      "password" => "token"
    )]
  end
  let(:dependency_files) { [pipeline_file] }
  let(:pipeline_file) do
    Dependabot::DependencyFile.new(name: "azure-pipelines.yml", content: pipeline_content)
  end
  let(:dependencies) { [dependency] }
  let(:dependency) { build_dependency("Maven", "3", "4") }

  def build_dependency(name, from, to, file: "azure-pipelines.yml")
    Dependabot::Dependency.new(
      name: name,
      version: to,
      previous_version: from,
      package_manager: "azure_pipelines",
      requirements: [{ requirement: to, file: file, source: nil, groups: [] }],
      previous_requirements: [{ requirement: from, file: file, source: nil, groups: [] }]
    )
  end

  it_behaves_like "a dependency file updater"

  describe "#updated_dependency_files" do
    let(:pipeline_content) do
      <<~YAML
        steps:
          # Build the project.
          - task: Maven@3
            inputs:
              mavenPomFile: pom.xml
      YAML
    end

    it "bumps the task and leaves the rest of the file untouched" do
      expect(updater.updated_dependency_files.first.content).to eq(
        <<~YAML
          steps:
            # Build the project.
            - task: Maven@4
              inputs:
                mavenPomFile: pom.xml
        YAML
      )
    end

    context "when updating two image pins and a task together" do
      let(:pipeline_content) { fixture("projects", "containers", "azure-pipelines.yml") }
      let(:dependencies) do
        parser = Dependabot::AzurePipelines::FileParser.new(dependency_files: dependency_files, source: nil)
        original = parser.parse.find { |dep| dep.name == "docker.io/library/postgres" }
        new_tags = { "16.3" => "16.4", "16.4" => "16.5" }
        updated_requirements = original.requirements.map do |requirement|
          source = requirement.source
          requirement.merge(source: source.merge(tag: new_tags.fetch(source[:tag])))
        end
        [
          build_dependency("Docker", "2", "3"),
          Dependabot::Dependency.new(
            name: original.name,
            version: "16.4",
            previous_version: original.version,
            package_manager: "docker",
            requirements: updated_requirements,
            previous_requirements: original.requirements
          )
        ]
      end

      it "updates only the intended YAML values without cascading" do
        expect(updater.updated_dependency_files.first.content).to eq(
          pipeline_content.sub("task: Docker@2", "task: Docker@3")
                          .sub("docker.io/library/postgres:16.3", "docker.io/library/postgres:16.4")
                          .sub("image: 'postgres:16.4'", "image: 'postgres:16.5'")
        )
      end
    end

    context "with a digest pin for an unchanged tag" do
      let(:old_digest) { "a" * 64 }
      let(:new_digest) { "b" * 64 }
      let(:pipeline_content) do
        <<~YAML
          container: "example.com/postgres:16.4@sha256:#{old_digest}" # pin
          steps:
            - script: echo ready
        YAML
      end
      let(:dependencies) do
        image = Dependabot::AzurePipelines::FileParser.new(dependency_files: dependency_files, source: nil).parse.first
        Dependabot::UpdateCheckers.for_dependency("azure_pipelines", image).new(
          dependency: image, dependency_files: dependency_files, credentials: credentials
        ).updated_dependencies(requirements_to_unlock: :own)
      end

      it "refreshes only the digest and keeps the tag" do
        repo_url = "https://example.com/v2/postgres"
        stub_request(:get, "#{repo_url}/tags/list").to_return(body: { name: "postgres", tags: ["16.4"] }.to_json)
        stub_request(:head, "#{repo_url}/manifests/16.4")
          .to_return(headers: { "Docker-Content-Digest" => "sha256:#{new_digest}" })
        [old_digest, new_digest].each do |digest|
          stub_request(:get, "#{repo_url}/manifests/sha256:#{digest}")
            .to_return(body: '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json"}')
        end

        expect(updater.updated_dependency_files.first.content).to eq(pipeline_content.sub(old_digest, new_digest))
      end
    end

    context "with a qualified private image using an Azure service connection" do
      let(:pipeline_content) do
        <<~YAML
          container: {image: example.azurecr.io/team/postgres:16.4, endpoint: azure-connection}
          services:
            not-updated: {image: team/postgres:16.4, endpoint: azure-connection}
          steps:
            - task: Docker@2
        YAML
      end
      let(:registry_url) { "https://example.azurecr.io/v2/team/postgres" }
      let(:update_cooldown) { nil }
      let(:credentials) do
        [
          Dependabot::Credential.new(
            "type" => "docker_registry",
            "registry" => "example.azurecr.io",
            "username" => "reader",
            "password" => "example-token"
          ),
          Dependabot::Credential.new(
            "type" => "docker_registry",
            "registry" => "mirror.example.com",
            "replaces-base" => true
          )
        ]
      end
      let(:dependencies) do
        image = Dependabot::AzurePipelines::FileParser.new(
          dependency_files: dependency_files, source: nil, credentials: credentials
        ).parse.find { |dep| dep.package_manager == "docker" }

        Dependabot::UpdateCheckers.for_dependency("azure_pipelines", image).new(
          dependency: image,
          dependency_files: dependency_files,
          credentials: credentials,
          update_cooldown: update_cooldown
        ).updated_dependencies(requirements_to_unlock: :own) + [build_dependency("Docker", "2", "3")]
      end

      before do
        tags_url = "#{registry_url}/tags/list"
        stub_request(:get, tags_url)
          .to_return(status: 401, headers: { "WWW-Authenticate" => 'Basic realm="registry"' })
        stub_request(:get, tags_url)
          .with(basic_auth: %w(reader example-token))
          .to_return(body: { name: "team/postgres", tags: %w(16.4 16.5) }.to_json)
      end

      it "uses the image registry and updates only the qualified image and task" do
        stub_request(:head, "#{registry_url}/manifests/16.4")
          .to_return(headers: { "Content-Type" => "application/vnd.oci.image.manifest.v1+json" })

        expect(updater.updated_dependency_files.first.content).to eq(
          pipeline_content.sub("example.azurecr.io/team/postgres:16.4", "example.azurecr.io/team/postgres:16.5")
                          .sub("task: Docker@2", "task: Docker@3")
        )
      end

      context "when the new image tag is within the cooldown window" do
        let(:update_cooldown) { Dependabot::Package::ReleaseCooldownOptions.new(default_days: 3) }

        it "holds back the image without holding back the task" do
          published_tags = { "16.4" => Time.now - (7 * 86_400), "16.5" => Time.now }
          published_tags.each_with_index do |(tag, published_at), index|
            digest = "sha256:#{index.to_s * 64}"
            stub_request(:get, "#{registry_url}/manifests/#{tag}")
              .to_return(body: "{}", headers: { "Docker-Content-Digest" => digest })
            stub_request(:head, "#{registry_url}/blobs/#{digest}")
              .to_return(headers: { "Last-Modified" => published_at.httpdate })
          end

          expect(updater.updated_dependency_files.first.content)
            .to eq(pipeline_content.sub("task: Docker@2", "task: Docker@3"))
        end
      end
    end

    context "with a quoted task reference" do
      let(:pipeline_content) { %(steps:\n  - task: "Maven@3"\n  - task: 'Maven@3'\n) }

      it "preserves the quoting style" do
        expect(updater.updated_dependency_files.first.content)
          .to eq(%(steps:\n  - task: "Maven@4"\n  - task: 'Maven@4'\n))
      end
    end

    context "with a trailing comment" do
      let(:pipeline_content) { "steps:\n  - task: Maven@3 # pinned deliberately\n" }

      it "keeps the comment" do
        expect(updater.updated_dependency_files.first.content)
          .to eq("steps:\n  - task: Maven@4 # pinned deliberately\n")
      end
    end

    context "with a task whose name is a prefix of another" do
      let(:dependency) { build_dependency("Docker", "1", "2") }
      let(:pipeline_content) { "steps:\n  - task: Docker@1\n  - task: DockerCompose@1\n" }

      it "only rewrites the task that was updated" do
        expect(updater.updated_dependency_files.first.content)
          .to eq("steps:\n  - task: Docker@2\n  - task: DockerCompose@1\n")
      end
    end

    context "with a full version pin" do
      let(:dependency) { build_dependency("GoTool", "0.3.1", "0.276.0") }
      let(:pipeline_content) { "steps:\n  - task: GoTool@0.3.1\n" }

      it "rewrites the whole version" do
        expect(updater.updated_dependency_files.first.content)
          .to eq("steps:\n  - task: GoTool@0.276.0\n")
      end
    end

    context "when the same task appears more than once" do
      let(:pipeline_content) { "steps:\n  - task: Maven@3\n  - task: Maven@3\n" }

      it "rewrites every occurrence" do
        expect(updater.updated_dependency_files.first.content)
          .to eq("steps:\n  - task: Maven@4\n  - task: Maven@4\n")
      end
    end

    context "when the file spells the task differently to the dependency" do
      # Azure DevOps matches task names case-insensitively, so both spellings are the
      # same dependency, but neither author asked for their casing to be changed.
      let(:pipeline_content) { "steps:\n  - task: maven@3\n  - task: MAVEN@3\n" }

      it "leaves the author's spelling alone" do
        expect(updater.updated_dependency_files.first.content)
          .to eq("steps:\n  - task: maven@4\n  - task: MAVEN@4\n")
      end
    end

    context "when the task is spread across two files" do
      let(:dependency_files) do
        [
          pipeline_file,
          Dependabot::DependencyFile.new(name: "ci/build.yml", content: "steps:\n  - task: Maven@3\n")
        ]
      end
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "Maven",
          version: "4",
          previous_version: "3",
          package_manager: "azure_pipelines",
          requirements: [
            { requirement: "4", file: "azure-pipelines.yml", source: nil, groups: [] },
            { requirement: "4", file: "ci/build.yml", source: nil, groups: [] }
          ],
          previous_requirements: [
            { requirement: "3", file: "azure-pipelines.yml", source: nil, groups: [] },
            { requirement: "3", file: "ci/build.yml", source: nil, groups: [] }
          ]
        )
      end

      it "updates both" do
        expect(updater.updated_dependency_files.map(&:name))
          .to contain_exactly("azure-pipelines.yml", "ci/build.yml")
      end
    end

    context "when a file has no requirement for the dependency" do
      let(:dependency_files) do
        [pipeline_file, Dependabot::DependencyFile.new(name: "ci/build.yml", content: "steps:\n  - task: Npm@1\n")]
      end

      it "leaves that file out of the result" do
        expect(updater.updated_dependency_files.map(&:name)).to eq(["azure-pipelines.yml"])
      end
    end

    context "with CRLF line endings" do
      let(:pipeline_content) { "steps:\r\n  - task: Maven@3\r\n" }

      it "updates the file and leaves the line endings alone" do
        expect(updater.updated_dependency_files.first.content)
          .to eq("steps:\r\n  - task: Maven@4\r\n")
      end
    end

    context "with a flow-style step list" do
      let(:pipeline_content) { "steps: [{ task: Maven@3 }]\n" }

      it "updates it" do
        expect(updater.updated_dependency_files.first.content).to eq("steps: [{ task: Maven@4 }]\n")
      end
    end

    context "with a variable or task input called task" do
      let(:pipeline_content) do
        <<~YAML
          variables:
            task: Maven@3
          steps:
            - task: Maven@3
              inputs:
                task: Maven@3
        YAML
      end

      # Only the step is a step. Rewriting the other two would change values the
      # pipeline author never pinned.
      it "only rewrites the step" do
        expect(updater.updated_dependency_files.first.content).to eq(
          <<~YAML
            variables:
              task: Maven@3
            steps:
              - task: Maven@4
                inputs:
                  task: Maven@3
          YAML
        )
      end
    end

    context "with task-looking text inside a script block" do
      let(:pipeline_content) do
        <<~YAML
          steps:
            - task: Maven@3
            - script: |
                - task: Maven@3
        YAML
      end

      it "updates the task step but leaves the script text alone" do
        expect(updater.updated_dependency_files.first.content).to eq(
          <<~YAML
            steps:
              - task: Maven@4
              - script: |
                  - task: Maven@3
          YAML
        )
      end
    end

    context "with a task in a stepList parameter default" do
      let(:pipeline_content) do
        <<~YAML
          parameters:
            - name: buildSteps
              type: stepList
              default:
                - task: Maven@3
        YAML
      end

      it "updates the task in the default step list" do
        expect(updater.updated_dependency_files.first.content).to include("- task: Maven@4")
      end
    end

    # Psych reports columns in characters while the file is rewritten by byte, so a
    # multi-byte character ahead of the reference must not shift the replacement.
    context "with multi-byte characters before the task reference" do
      let(:pipeline_content) { "# Bouw met Maven – één stap\nsteps:\n  - displayName: Bouw ✓\n    task: Maven@3\n" }

      it "rewrites exactly the task reference" do
        expect(updater.updated_dependency_files.first.content)
          .to eq("# Bouw met Maven – één stap\nsteps:\n  - displayName: Bouw ✓\n    task: Maven@4\n")
      end
    end

    context "with a task referenced by GUID or by its contribution-qualified name" do
      let(:guid) { "ac4ee482-65da-4485-a532-7b085873e532" }
      let(:qualified) { "publisher.extension.task.PrivateTask" }
      let(:pipeline_content) { "steps:\n  - task: #{guid}@3\n  - task: #{qualified}@3\n" }
      let(:dependencies) { [build_dependency(guid, "3", "4"), build_dependency(qualified, "3", "4")] }

      it "rewrites both references as written" do
        expect(updater.updated_dependency_files.first.content)
          .to eq("steps:\n  - task: #{guid}@4\n  - task: #{qualified}@4\n")
      end
    end

    context "when one file pins the same task at two versions" do
      let(:pipeline_content) { "steps:\n  - task: Maven@2\n  - task: Maven@3\n" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "Maven",
          version: "4",
          previous_version: "2",
          package_manager: "azure_pipelines",
          requirements: [
            { requirement: "4", file: "azure-pipelines.yml", source: nil, groups: [] },
            { requirement: "4", file: "azure-pipelines.yml", source: nil, groups: [] }
          ],
          previous_requirements: [
            { requirement: "2", file: "azure-pipelines.yml", source: nil, groups: [] },
            { requirement: "3", file: "azure-pipelines.yml", source: nil, groups: [] }
          ]
        )
      end

      it "updates both, rather than the first and a claim to have done the rest" do
        expect(updater.updated_dependency_files.first.content)
          .to eq("steps:\n  - task: Maven@4\n  - task: Maven@4\n")
      end
    end

    context "when two files pin the same task at different precision" do
      let(:dependency_files) do
        [
          pipeline_file,
          Dependabot::DependencyFile.new(name: "ci/build.yml", content: "steps:\n  - task: Maven@3.250.0\n")
        ]
      end
      let(:pipeline_content) { "steps:\n  - task: Maven@3\n" }
      let(:dependency) do
        Dependabot::Dependency.new(
          name: "Maven",
          version: "4.276.0",
          previous_version: "3",
          package_manager: "azure_pipelines",
          requirements: [
            { requirement: "4", file: "azure-pipelines.yml", source: nil, groups: [] },
            { requirement: "4.276.0", file: "ci/build.yml", source: nil, groups: [] }
          ],
          previous_requirements: [
            { requirement: "3", file: "azure-pipelines.yml", source: nil, groups: [] },
            { requirement: "3.250.0", file: "ci/build.yml", source: nil, groups: [] }
          ]
        )
      end

      it "keeps each file at the precision it was written with" do
        contents = updater.updated_dependency_files.to_h { |file| [file.name, file.content] }

        expect(contents["azure-pipelines.yml"]).to eq("steps:\n  - task: Maven@4\n")
        expect(contents["ci/build.yml"]).to eq("steps:\n  - task: Maven@4.276.0\n")
      end
    end

    context "when a shorter requirement prefixes a longer version" do
      let(:pipeline_content) { "steps:\n  - task: Maven@3\n  - task: Maven@3.250.0\n" }

      it "does not rewrite the full pin when updating the major pin" do
        expect(updater.updated_dependency_files.first.content)
          .to eq("steps:\n  - task: Maven@4\n  - task: Maven@3.250.0\n")
      end
    end

    context "when the reference cannot be found in the file it was parsed from" do
      let(:pipeline_content) { "steps:\n  - script: echo nothing to see here\n" }

      it "raises rather than silently producing an unchanged file" do
        expect { updater.updated_dependency_files }
          .to raise_error(Dependabot::DependencyFileContentNotChanged)
      end
    end
  end

  describe ".updated_files_regex" do
    it "matches YAML files" do
      expect(described_class.updated_files_regex.any? { |re| "azure-pipelines.yml".match?(re) }).to be(true)
      expect(described_class.updated_files_regex.any? { |re| "ci/build.yaml".match?(re) }).to be(true)
    end
  end
end
