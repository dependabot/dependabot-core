# typed: false
# frozen_string_literal: true

require "spec_helper"
require "support/dependency_file_helpers"

require "dependabot/dependency"
require "dependabot/dependency_group_engine"
require "dependabot/dependency_snapshot"
require "dependabot/job"
require "dependabot/experiments"

RSpec.describe Dependabot::DependencyGroupEngine do
  include DependencyFileHelpers

  let(:dependency_group_engine) { described_class.from_job_config(job: job) }
  let(:source) do
    Dependabot::Source.new(
      provider: "github",
      repo: "gocardless/bump",
      directory: "/",
      branch: "master"
    )
  end
  let(:security_updates_only) { false }
  let(:dependencies) { nil }
  let(:group_definitions) do
    dependency_groups_config.map { |group| Dependabot::Job::DependencyGroupDefinition.from_hash(group) }
  end
  let(:job) do
    instance_double(
      Dependabot::Job,
      dependency_groups: group_definitions,
      source: source,
      dependencies: dependencies,
      security_updates_only?: security_updates_only
    )
  end

  let(:dummy_pkg_a) do
    Dependabot::Dependency.new(
      name: "dummy-pkg-a",
      package_manager: "bundler",
      version: "1.1.0",
      requirements: [
        {
          file: "Gemfile",
          requirement: "~> 1.1.0",
          groups: ["default"],
          source: nil
        }
      ],
      directory: "/"
    )
  end

  let(:dummy_pkg_b) do
    Dependabot::Dependency.new(
      name: "dummy-pkg-b",
      package_manager: "bundler",
      version: "1.1.0",
      requirements: [
        {
          file: "Gemfile",
          requirement: "~> 1.1.0",
          groups: ["default"],
          source: nil
        }
      ],
      directory: "/"
    )
  end

  let(:dummy_pkg_c) do
    Dependabot::Dependency.new(
      name: "dummy-pkg-c",
      package_manager: "bundler",
      version: "1.1.0",
      requirements: [
        {
          file: "Gemfile",
          requirement: "~> 1.1.0",
          groups: ["default"],
          source: nil
        }
      ],
      directory: "/"
    )
  end

  let(:ungrouped_pkg) do
    Dependabot::Dependency.new(
      name: "ungrouped_pkg",
      package_manager: "bundler",
      version: "1.1.0",
      requirements: [
        {
          file: "Gemfile",
          requirement: "~> 1.1.0",
          groups: ["default"],
          source: nil
        }
      ],
      directory: "/"
    )
  end

  context "with a pattern group followed by a patternless catch-all" do
    let(:dependency_groups_config) do
      [
        { "name" => "aws", "rules" => { "patterns" => ["@aws-sdk/*"] } },
        { "name" => "minor-and-patch", "rules" => { "update-types" => %w(minor patch) } }
      ]
    end
    let(:aws_dependency) do
      Dependabot::Dependency.new(
        name: "@aws-sdk/client-dynamodb",
        version: "3.1000.0",
        package_manager: "npm_and_yarn",
        requirements: [],
        directory: "/"
      )
    end
    let(:other_dependency) do
      Dependabot::Dependency.new(
        name: "@apollo/client",
        version: "4.0.0",
        package_manager: "npm_and_yarn",
        requirements: [],
        directory: "/"
      )
    end

    it "assigns the matching dependency only to the pattern group and other dependencies to the catch-all" do
      dependency_group_engine.assign_to_groups!(dependencies: [aws_dependency, other_dependency])

      expect(dependency_group_engine.find_group(name: "aws").dependencies).to eq([aws_dependency])
      expect(dependency_group_engine.find_group(name: "minor-and-patch").dependencies).to eq([other_dependency])
    end

    context "when the patternless group comes first" do
      let(:dependency_groups_config) { super().reverse }

      it "keeps the dependency available for both groups' update types" do
        dependency_group_engine.assign_to_groups!(dependencies: [aws_dependency, other_dependency])

        expect(dependency_group_engine.find_group(name: "minor-and-patch").dependencies)
          .to eq([aws_dependency, other_dependency])
        expect(dependency_group_engine.find_group(name: "aws").dependencies).to eq([aws_dependency])
      end

      context "when the earlier patternless group accepts every update type" do
        let(:dependency_groups_config) do
          [
            { "name" => "all", "rules" => {} },
            { "name" => "aws", "rules" => { "patterns" => ["@aws-sdk/*"] } }
          ]
        end

        it "keeps the dependency only in the first group" do
          dependency_group_engine.assign_to_groups!(dependencies: [aws_dependency])

          expect(dependency_group_engine.find_group(name: "all").dependencies).to eq([aws_dependency])
          expect(dependency_group_engine.find_group(name: "aws").dependencies).to be_empty
        end
      end
    end

    context "when the earlier pattern group excludes the dependency" do
      let(:dependency_groups_config) do
        [
          { "name" => "aws", "rules" => { "patterns" => ["@aws-sdk/*"], "exclude-patterns" => ["*dynamodb"] } },
          { "name" => "minor-and-patch", "rules" => { "update-types" => %w(minor patch) } }
        ]
      end

      it "assigns the dependency to the catch-all" do
        dependency_group_engine.assign_to_groups!(dependencies: [aws_dependency])

        expect(dependency_group_engine.find_group(name: "aws").dependencies).to be_empty
        expect(dependency_group_engine.find_group(name: "minor-and-patch").dependencies).to eq([aws_dependency])
      end
    end

    context "when the later group only has exclude-patterns" do
      let(:dependency_groups_config) do
        [
          { "name" => "aws", "rules" => { "patterns" => ["@aws-sdk/*"] } },
          { "name" => "other", "rules" => { "exclude-patterns" => ["@apollo/*"] } }
        ]
      end

      it "does not duplicate the matching dependency or group excluded dependencies" do
        dependency_group_engine.assign_to_groups!(dependencies: [aws_dependency, other_dependency])

        expect(dependency_group_engine.find_group(name: "aws").dependencies).to eq([aws_dependency])
        expect(dependency_group_engine.find_group(name: "other").dependencies).to be_empty
        expect(dependency_group_engine.ungrouped_dependencies).to eq([other_dependency])
      end
    end

    context "when both groups have no patterns" do
      let(:dependency_groups_config) do
        [
          { "name" => "first", "rules" => { "exclude-patterns" => ["@aws-sdk/*"] } },
          { "name" => "second", "rules" => { "update-types" => %w(minor patch) } }
        ]
      end

      it "preserves matching membership in both groups" do
        dependency_group_engine.assign_to_groups!(dependencies: [aws_dependency, other_dependency])

        expect(dependency_group_engine.find_group(name: "first").dependencies).to eq([other_dependency])
        expect(dependency_group_engine.find_group(name: "second").dependencies)
          .to eq([aws_dependency, other_dependency])
      end
    end

    context "when the later group only has dependency-type" do
      let(:dependency_groups_config) do
        [
          { "name" => "aws", "rules" => { "patterns" => ["@aws-sdk/*"] } },
          { "name" => "production", "rules" => { "dependency-type" => "production" } }
        ]
      end
      let(:job) do
        instance_double(
          Dependabot::Job,
          dependency_groups: group_definitions,
          source: source,
          dependencies: dependencies,
          security_updates_only?: false,
          package_manager: "npm_and_yarn"
        )
      end
      let(:aws_dependency) do
        Dependabot::Dependency.new(
          name: "@aws-sdk/client-dynamodb",
          version: "3.1000.0",
          package_manager: "npm_and_yarn",
          directory: "/",
          requirements: [{ file: "package.json", requirement: "^3.0.0", groups: ["dependencies"], source: nil }]
        )
      end

      it "does not duplicate a matching production dependency" do
        allow(aws_dependency).to receive(:production?).and_return(true)
        dependency_group_engine.assign_to_groups!(dependencies: [aws_dependency])

        expect(dependency_group_engine.find_group(name: "aws").dependencies).to eq([aws_dependency])
        expect(dependency_group_engine.find_group(name: "production").dependencies).to be_empty
      end
    end

    context "when update-type rules only partially overlap" do
      let(:dependency_groups_config) do
        [
          { "name" => "aws-minor", "rules" => { "patterns" => ["@aws-sdk/*"], "update-types" => ["minor"] } },
          { "name" => "minor-and-patch", "rules" => { "update-types" => %w(minor patch) } }
        ]
      end

      it "keeps the dependency in the catch-all for update types the earlier group does not cover" do
        dependency_group_engine.assign_to_groups!(dependencies: [aws_dependency])

        expect(dependency_group_engine.find_group(name: "aws-minor").dependencies).to eq([aws_dependency])
        expect(dependency_group_engine.find_group(name: "minor-and-patch").dependencies).to eq([aws_dependency])
      end
    end

    context "when an earlier patternless group only covers some of a later pattern group's update types" do
      let(:dependency_groups_config) do
        [
          { "name" => "minor-and-patch", "rules" => { "update-types" => %w(minor patch) } },
          { "name" => "aws", "rules" => { "patterns" => ["@aws-sdk/*"] } }
        ]
      end

      it "keeps the dependency available to the later pattern group" do
        dependency_group_engine.assign_to_groups!(dependencies: [aws_dependency])

        expect(dependency_group_engine.find_group(name: "minor-and-patch").dependencies).to eq([aws_dependency])
        expect(dependency_group_engine.find_group(name: "aws").dependencies).to eq([aws_dependency])
      end
    end

    context "when a later exact pattern beats an earlier wildcard through a catch-all" do
      let(:dependency_groups_config) do
        [
          { "name" => "prefix", "rules" => { "patterns" => ["foo*"] } },
          { "name" => "catch-all", "rules" => {} },
          { "name" => "exact", "rules" => { "patterns" => ["foo-bar"] } }
        ]
      end
      let(:foo_dependency) do
        Dependabot::Dependency.new(
          name: "foo-bar",
          version: "1.0.0",
          package_manager: "bundler",
          requirements: [],
          directory: "/"
        )
      end

      it "assigns the dependency to the most specific matching group" do
        dependency_group_engine.assign_to_groups!(dependencies: [foo_dependency])

        expect(dependency_group_engine.find_group(name: "prefix").dependencies).to be_empty
        expect(dependency_group_engine.find_group(name: "catch-all").dependencies).to be_empty
        expect(dependency_group_engine.find_group(name: "exact").dependencies).to eq([foo_dependency])
      end
    end

    context "when an earlier pattern group loses to a major-only group" do
      let(:dependency_groups_config) do
        [
          { "name" => "all", "rules" => { "patterns" => ["*"] } },
          { "name" => "minor-and-patch", "rules" => { "update-types" => %w(minor patch) } },
          { "name" => "major", "rules" => { "patterns" => ["@aws-sdk/client-dynamodb"],
                                            "update-types" => ["major"] } }
        ]
      end

      it "assigns the dependency to the most specific compatible pattern groups" do
        dependency_group_engine.assign_to_groups!(dependencies: [aws_dependency])

        expect(dependency_group_engine.find_group(name: "all").dependencies).to eq([aws_dependency])
        expect(dependency_group_engine.find_group(name: "minor-and-patch").dependencies).to be_empty
        expect(dependency_group_engine.find_group(name: "major").dependencies).to eq([aws_dependency])
      end
    end

    context "when an earlier wildcard loses to a patternless group" do
      let(:dependency_groups_config) do
        [
          { "name" => "first", "rules" => {} },
          { "name" => "all", "rules" => { "patterns" => ["*"] } },
          { "name" => "last", "rules" => { "update-types" => %w(minor patch) } }
        ]
      end

      it "does not defer to a wildcard that does not own the dependency" do
        dependency_group_engine.assign_to_groups!(dependencies: [aws_dependency])

        expect(dependency_group_engine.find_group(name: "first").dependencies).to eq([aws_dependency])
        expect(dependency_group_engine.find_group(name: "all").dependencies).to be_empty
        expect(dependency_group_engine.find_group(name: "last").dependencies).to eq([aws_dependency])
      end
    end
  end

  context "when a dependency-name group creates dynamic subgroups" do
    let(:dependency_groups_config) do
      [
        { "name" => "per-dependency", "rules" => { "group-by" => "dependency-name" } },
        { "name" => "all-dependencies", "rules" => { "patterns" => ["*"] } }
      ]
    end
    let(:aws_dependency) do
      Dependabot::Dependency.new(
        name: "@aws-sdk/client-dynamodb",
        version: "3.1000.0",
        package_manager: "npm_and_yarn",
        requirements: [],
        directory: "/"
      )
    end

    it "assigns the dependency only to its dynamic subgroup" do
      dependency_group_engine.assign_to_groups!(dependencies: [aws_dependency])

      expect(dependency_group_engine.find_group(name: "all-dependencies").dependencies).to be_empty
      expect(dependency_group_engine.find_group(name: "per-dependency/@aws-sdk/client-dynamodb").dependencies)
        .to eq([aws_dependency])
    end

    context "with a major-only group and a minor-and-patch name group" do
      let(:dependency_groups_config) do
        [
          { "name" => "per-dependency",
            "rules" => { "group-by" => "dependency-name", "update-types" => %w(minor patch) } },
          { "name" => "major", "rules" => { "patterns" => ["*"], "update-types" => ["major"] } }
        ]
      end

      it "preserves the dependency in both groups for their distinct update types" do
        dependency_group_engine.assign_to_groups!(dependencies: [aws_dependency])

        expect(dependency_group_engine.find_group(name: "major").dependencies).to eq([aws_dependency])
        expect(dependency_group_engine.find_group(name: "per-dependency/@aws-sdk/client-dynamodb").dependencies)
          .to eq([aws_dependency])
      end

      context "when a patternless group has already been assigned a dependency" do
        let(:dependency_groups_config) do
          [
            {
              "name" => "per-dependency",
              "rules" => {
                "group-by" => "dependency-name",
                "patterns" => ["*"],
                "update-types" => ["major"]
              }
            },
            { "name" => "catch-all", "rules" => {} }
          ]
        end

        it "still creates a more specific dependency-name subgroup" do
          dependency_group_engine.assign_to_groups!(dependencies: [dummy_pkg_a])

          subgroup = dependency_group_engine.find_group(name: "per-dependency/dummy-pkg-a")
          expect(subgroup).not_to be_nil
          expect(subgroup.dependencies).to eq([dummy_pkg_a])
        end
      end
    end

    context "with competing dependency-name groups" do
      let(:dependency_groups_config) do
        [
          { "name" => "specific", "rules" => { "group-by" => "dependency-name", "patterns" => ["@aws-sdk/*"] } },
          { "name" => "generic", "rules" => { "group-by" => "dependency-name", "patterns" => ["*"] } }
        ]
      end

      it "assigns the dependency to the more specific parent's subgroup" do
        dependency_group_engine.assign_to_groups!(dependencies: [aws_dependency])

        expect(dependency_group_engine.find_group(name: "specific/@aws-sdk/client-dynamodb").dependencies)
          .to eq([aws_dependency])
        generic = dependency_group_engine.find_group(name: "generic/@aws-sdk/client-dynamodb")
        expect(generic.nil? || generic.dependencies.empty?).to be true
      end

      context "when the more specific parent is listed later" do
        let(:dependency_groups_config) { super().reverse }

        it "still assigns the dependency to the more specific parent's subgroup" do
          dependency_group_engine.assign_to_groups!(dependencies: [aws_dependency])

          expect(dependency_group_engine.find_group(name: "specific/@aws-sdk/client-dynamodb").dependencies)
            .to eq([aws_dependency])
          generic = dependency_group_engine.find_group(name: "generic/@aws-sdk/client-dynamodb")
          expect(generic.nil? || generic.dependencies.empty?).to be true
        end
      end

      context "when the parents have equal specificity" do
        let(:dependency_groups_config) do
          [
            { "name" => "first", "rules" => { "group-by" => "dependency-name", "patterns" => ["*"] } },
            { "name" => "second", "rules" => { "group-by" => "dependency-name", "patterns" => ["*"] } }
          ]
        end

        it "assigns the dependency to the first parent's subgroup" do
          dependency_group_engine.assign_to_groups!(dependencies: [aws_dependency])

          expect(dependency_group_engine.find_group(name: "first/@aws-sdk/client-dynamodb").dependencies)
            .to eq([aws_dependency])
          second = dependency_group_engine.find_group(name: "second/@aws-sdk/client-dynamodb")
          expect(second.nil? || second.dependencies.empty?).to be true
        end
      end

      context "when only the generic parent covers the specific parent's update types" do
        let(:dependency_groups_config) do
          [
            { "name" => "specific",
              "rules" => { "group-by" => "dependency-name", "patterns" => ["@aws-sdk/*"],
                           "update-types" => ["minor"] } },
            { "name" => "generic", "rules" => { "group-by" => "dependency-name", "patterns" => ["*"] } }
          ]
        end

        it "keeps the dependency in both subgroups for their eligible update types" do
          dependency_group_engine.assign_to_groups!(dependencies: [aws_dependency])

          expect(dependency_group_engine.find_group(name: "specific/@aws-sdk/client-dynamodb").dependencies)
            .to eq([aws_dependency])
          generic = dependency_group_engine.find_group(name: "generic/@aws-sdk/client-dynamodb")
          expect(generic&.dependencies).to eq([aws_dependency])
        end
      end
    end
  end

  context "when a job has grouped configured, and it's a version update" do
    let(:dependency_groups_config) do
      [
        {
          "name" => "group-a",
          "rules" => {
            "patterns" => ["dummy-pkg-*"],
            "exclude-patterns" => ["dummy-pkg-b"]
          }
        },
        {
          "name" => "group-b",
          "applies-to" => "security-updates",
          "rules" => {
            "patterns" => %w(dummy-pkg-b dummy-pkg-c)
          }
        }
      ]
    end

    describe "::from_job_config" do
      it "filters out the security update" do
        expect(dependency_group_engine.dependency_groups.length).to be(1)
        expect(dependency_group_engine.dependency_groups.map(&:name)).to eql(%w(group-a))
      end
    end

    context "when it's a security update" do
      let(:security_updates_only) { true }
      let(:dependencies) { %w(dummy-pkg-a dummy-pkg-b dummy-pkg-c ungrouped_pkg) }

      describe "::from_job_config" do
        it "filters out the version update" do
          expect(dependency_group_engine.dependency_groups.length).to be(1)
          expect(dependency_group_engine.dependency_groups.map(&:name)).to eql(%w(group-b))
        end
      end
    end
  end

  context "when a job has groups configured" do
    let(:dependency_groups_config) do
      [
        {
          "name" => "group-a",
          "rules" => {
            "patterns" => ["dummy-pkg-*"],
            "exclude-patterns" => ["dummy-pkg-b"]
          }
        },
        {
          "name" => "group-b",
          "rules" => {
            "patterns" => %w(dummy-pkg-b dummy-pkg-c)
          }
        }
      ]
    end

    describe "::from_job_config" do
      it "registers the dependency groups" do
        expect(dependency_group_engine.dependency_groups.length).to be(2)
        expect(dependency_group_engine.dependency_groups.map(&:name)).to eql(%w(group-a group-b))
        expect(dependency_group_engine.dependency_groups.map(&:dependencies)).to all(be_empty)
      end
    end

    describe "#find_group" do
      it "retrieves a defined group by name" do
        group_a = dependency_group_engine.find_group(name: "group-a")
        expect(group_a.rules).to eql(
          {
            "patterns" => ["dummy-pkg-*"],
            "exclude-patterns" => ["dummy-pkg-b"]
          }
        )
      end

      it "returns nil if the group does not exist" do
        expect(dependency_group_engine.find_group(name: "no-such-thing")).to be_nil
      end
    end

    describe "#assign_to_groups!" do
      context "when all groups have at least one dependency that matches" do
        let(:dependencies) { [dummy_pkg_a, dummy_pkg_b, dummy_pkg_c, ungrouped_pkg] }

        before do
          dependency_group_engine.assign_to_groups!(dependencies: dependencies)
        end

        it "assigns dependencies to the most specific matching group" do
          group_a = dependency_group_engine.find_group(name: "group-a")
          # dummy-pkg-c matches both groups but group-b has an exact pattern match,
          # so with specificity enforcement it only goes to group-b
          expect(group_a.dependencies).to eql([dummy_pkg_a])

          group_b = dependency_group_engine.find_group(name: "group-b")
          expect(group_b.dependencies).to eql([dummy_pkg_b, dummy_pkg_c])
        end

        it "keeps a list of any dependencies that do not match any groups" do
          expect(dependency_group_engine.ungrouped_dependencies).to eql([ungrouped_pkg])
        end
      end

      context "when one group has no matching dependencies" do
        let(:dependencies) { [dummy_pkg_a] }

        it "warns that the group is misconfigured" do
          expect(Dependabot.logger).to receive(:warn).with(
            <<~WARN
              Please check your configuration as there are groups where no dependencies match:
              - group-b

              This can happen if:
              - the group's 'pattern' rules are misspelled
              - your configuration's 'allow' rules do not permit any of the dependencies that match the group
              - the dependencies that match the group rules have been removed from your project
            WARN
          )

          dependency_group_engine.assign_to_groups!(dependencies: dependencies)
        end
      end

      context "when no groups have any matching dependencies" do
        let(:dependencies) { [ungrouped_pkg] }

        it "warns that the groups are misconfigured" do
          expect(Dependabot.logger).to receive(:warn).with(
            <<~WARN
              Please check your configuration as there are groups where no dependencies match:
              - group-a
              - group-b

              This can happen if:
              - the group's 'pattern' rules are misspelled
              - your configuration's 'allow' rules do not permit any of the dependencies that match the group
              - the dependencies that match the group rules have been removed from your project
            WARN
          )

          dependency_group_engine.assign_to_groups!(dependencies: dependencies)
        end
      end
    end

    context "with pattern specificity enforcement" do
      let(:dependency_groups_config) do
        [
          {
            "name" => "generic-group",
            "rules" => {
              "patterns" => ["*"]
            }
          },
          {
            "name" => "specific-group",
            "rules" => {
              "patterns" => ["dummy-pkg-*"]
            }
          },
          {
            "name" => "very-specific-group",
            "rules" => {
              "patterns" => ["dummy-pkg-a"]
            }
          }
        ]
      end

      let(:dependencies) { [dummy_pkg_a, dummy_pkg_b, ungrouped_pkg] }

      before do
        dependency_group_engine.assign_to_groups!(dependencies: dependencies)
      end

      it "assigns dependencies to most specific matching groups only" do
        generic_group = dependency_group_engine.find_group(name: "generic-group")
        specific_group = dependency_group_engine.find_group(name: "specific-group")
        very_specific_group = dependency_group_engine.find_group(name: "very-specific-group")

        # dummy-pkg-a should only be in the most specific group (very-specific-group)
        expect(very_specific_group.dependencies).to include(dummy_pkg_a)
        expect(specific_group.dependencies).not_to include(dummy_pkg_a)
        expect(generic_group.dependencies).not_to include(dummy_pkg_a)

        # dummy-pkg-b should be in specific-group (most specific match)
        expect(specific_group.dependencies).to include(dummy_pkg_b)
        expect(generic_group.dependencies).not_to include(dummy_pkg_b)

        # ungrouped_pkg should be in generic-group (only match)
        expect(generic_group.dependencies).to include(ungrouped_pkg)
      end

      it "keeps dependencies ungrouped if they don't match any patterns" do
        # All dependencies should be grouped in this test case
        expect(dependency_group_engine.ungrouped_dependencies).to be_empty
      end

      describe "#should_skip_due_to_specificity?" do
        let(:generic_group) { dependency_group_engine.find_group(name: "generic-group") }
        let(:specific_group) { dependency_group_engine.find_group(name: "specific-group") }
        let(:very_specific_group) { dependency_group_engine.find_group(name: "very-specific-group") }
        let(:specificity_calculator) { Dependabot::Updater::PatternSpecificityCalculator.new }

        it "returns true when dependency belongs to more specific group" do
          # dummy-pkg-a belongs to very-specific-group, so should skip generic and specific groups
          expect(
            dependency_group_engine.send(
              :should_skip_due_to_specificity?,
              generic_group,
              dummy_pkg_a,
              specificity_calculator
            )
          ).to be(true)
          expect(
            dependency_group_engine.send(
              :should_skip_due_to_specificity?,
              specific_group,
              dummy_pkg_a,
              specificity_calculator
            )
          ).to be(true)
        end

        it "returns false when dependency belongs to most specific group" do
          # dummy-pkg-a in very-specific-group (most specific) should not be skipped
          expect(
            dependency_group_engine.send(
              :should_skip_due_to_specificity?,
              very_specific_group,
              dummy_pkg_a,
              specificity_calculator
            )
          ).to be(false)
        end

        it "returns false when no more specific group exists" do
          # ungrouped_pkg only matches generic-group, so should not be skipped
          expect(
            dependency_group_engine.send(
              :should_skip_due_to_specificity?,
              generic_group,
              ungrouped_pkg,
              specificity_calculator
            )
          ).to be(false)
        end
      end
    end

    context "when a job has no groups configured" do
      let(:dependency_groups_config) { [] }

      describe "::from_job_config" do
        it "registers no dependency groups" do
          expect(dependency_group_engine.dependency_groups).to be_empty
        end
      end

      describe "#assign_to_groups!" do
        let(:dummy_pkg_a) do
          Dependabot::Dependency.new(
            name: "dummy-pkg-a",
            package_manager: "bundler",
            version: "1.1.0",
            requirements: [
              {
                file: "Gemfile",
                requirement: "~> 1.1.0",
                groups: ["default"],
                source: nil
              }
            ],
            directory: "/"
          )
        end

        let(:dummy_pkg_b) do
          Dependabot::Dependency.new(
            name: "dummy-pkg-b",
            package_manager: "bundler",
            version: "1.1.0",
            requirements: [
              {
                file: "Gemfile",
                requirement: "~> 1.1.0",
                groups: ["default"],
                source: nil
              }
            ],
            directory: "/"
          )
        end

        let(:dependencies) { [dummy_pkg_a, dummy_pkg_b] }

        before do
          dependency_group_engine.assign_to_groups!(dependencies: dependencies)
        end

        it "lists all dependencies as ungrouped" do
          expect(dependency_group_engine.ungrouped_dependencies).to eql(dependencies)
        end
      end
    end
  end

  context "when a job has group-by: dependency-name configured" do
    let(:dependency_groups_config) do
      [
        {
          "name" => "per-dependency",
          "rules" => {
            "patterns" => ["dummy-pkg-*"],
            "group-by" => "dependency-name",
            "update-types" => %w(minor patch)
          }
        }
      ]
    end

    describe "#assign_to_groups!" do
      let(:dependencies) { [dummy_pkg_a, dummy_pkg_b] }

      before do
        dependency_group_engine.assign_to_groups!(dependencies: dependencies)
      end

      it "creates subgroups for each dependency name" do
        subgroup_a = dependency_group_engine.find_group(name: "per-dependency/dummy-pkg-a")
        subgroup_b = dependency_group_engine.find_group(name: "per-dependency/dummy-pkg-b")
        expect(subgroup_a).not_to be_nil
        expect(subgroup_b).not_to be_nil
        expect(subgroup_a.dependencies).to eql([dummy_pkg_a])
        expect(subgroup_b.dependencies).to eql([dummy_pkg_b])
      end

      it "clears parent group dependencies" do
        parent = dependency_group_engine.find_group(name: "per-dependency")
        expect(parent.dependencies).to be_empty
      end

      it "preserves group-by in subgroup rules" do
        subgroup = dependency_group_engine.find_group(name: "per-dependency/dummy-pkg-a")
        expect(subgroup.rules["group-by"]).to eql("dependency-name")
      end

      it "subgroups return true for group_by_dependency_name?" do
        subgroup = dependency_group_engine.find_group(name: "per-dependency/dummy-pkg-a")
        expect(subgroup.group_by_dependency_name?).to be(true)
      end

      it "preserves update-types in subgroup rules" do
        subgroup = dependency_group_engine.find_group(name: "per-dependency/dummy-pkg-a")
        expect(subgroup.rules["update-types"]).to eql(%w(minor patch))
      end

      it "does not treat subgroups as parents on subsequent calls" do
        # Simulate second directory by calling assign_to_groups! again
        new_pkg_a = Dependabot::Dependency.new(
          name: "dummy-pkg-a",
          package_manager: "bundler",
          version: "1.1.0",
          requirements: [
            {
              file: "Gemfile",
              requirement: "~> 1.1.0",
              groups: ["default"],
              source: nil
            }
          ],
          directory: "/app-b"
        )
        dependency_group_engine.assign_to_groups!(dependencies: [new_pkg_a])

        # Should reuse the existing subgroup rather than creating a duplicate
        subgroups_a = dependency_group_engine.dependency_groups.select do |g|
          g.name == "per-dependency/dummy-pkg-a"
        end
        expect(subgroups_a.length).to be(1)
        expect(subgroups_a.first.dependencies).to contain_exactly(dummy_pkg_a, new_pkg_a)

        # Should have no sub-sub-groups
        nested = dependency_group_engine.dependency_groups.select do |g|
          g.name.start_with?("per-dependency/dummy-pkg-a/")
        end
        expect(nested).to be_empty
      end

      it "does not mark subgroup dependencies as ungrouped" do
        expect(dependency_group_engine.ungrouped_dependencies).to be_empty
      end
    end
  end

  describe "::from_job_config validation" do
    let(:dependency_groups_config) do
      [
        {
          "name" => "test-group",
          "rules" => {
            "dependency-type" => "production"
          }
        }
      ]
    end

    context "when dependency-type is used with a supported package manager" do
      %w(bundler composer hex maven npm_and_yarn pip uv).each do |package_manager|
        context "with #{package_manager}" do
          let(:job) do
            instance_double(
              Dependabot::Job,
              dependency_groups: group_definitions,
              source: source,
              dependencies: nil,
              security_updates_only?: false,
              package_manager: package_manager
            )
          end

          it "does not log a warning" do
            expect(Dependabot.logger).not_to receive(:warn)
            dependency_group_engine
          end
        end
      end
    end

    context "when dependency-type is used with an unsupported package manager" do
      %w(gradle go_modules cargo docker terraform).each do |package_manager|
        context "with #{package_manager}" do
          let(:job) do
            instance_double(
              Dependabot::Job,
              dependency_groups: group_definitions,
              source: source,
              dependencies: nil,
              security_updates_only?: false,
              package_manager: package_manager
            )
          end

          it "logs a warning about unsupported option" do
            expect(Dependabot.logger).to receive(:warn).with(
              a_string_matching(
                /The 'dependency-type' option is not supported for the '#{package_manager}' package manager/
              )
            )
            dependency_group_engine
          end

          it "includes the group name in the warning message" do
            expect(Dependabot.logger).to receive(:warn).with(
              a_string_matching(/Affected groups: test-group/)
            )
            dependency_group_engine
          end

          it "lists supported package managers in the warning message" do
            expect(Dependabot.logger).to receive(:warn).with(
              a_string_matching(/bundler, composer, hex, maven, npm_and_yarn, pip, uv/)
            )
            dependency_group_engine
          end
        end
      end
    end

    context "when multiple groups use dependency-type with an unsupported package manager" do
      let(:dependency_groups_config) do
        [
          {
            "name" => "group-one",
            "rules" => {
              "dependency-type" => "production"
            }
          },
          {
            "name" => "group-two",
            "rules" => {
              "dependency-type" => "development"
            }
          }
        ]
      end

      let(:job) do
        instance_double(
          Dependabot::Job,
          dependency_groups: group_definitions,
          source: source,
          dependencies: nil,
          security_updates_only?: false,
          package_manager: "gradle"
        )
      end

      it "logs a warning mentioning all affected groups" do
        expect(Dependabot.logger).to receive(:warn).with(
          a_string_matching(/Affected groups: group-one, group-two/)
        )
        dependency_group_engine
      end
    end

    context "when groups don't use dependency-type with an unsupported package manager" do
      let(:dependency_groups_config) do
        [
          {
            "name" => "test-group",
            "rules" => {
              "patterns" => ["dummy-*"]
            }
          }
        ]
      end

      let(:job) do
        instance_double(
          Dependabot::Job,
          dependency_groups: group_definitions,
          source: source,
          dependencies: nil,
          security_updates_only?: false,
          package_manager: "gradle"
        )
      end

      it "does not log a warning" do
        expect(Dependabot.logger).not_to receive(:warn)
        dependency_group_engine
      end
    end
  end

  context "when a group has group-by: dependency-name configured" do
    let(:dummy_pkg_a_dir1) do
      Dependabot::Dependency.new(
        name: "dummy-pkg-a",
        package_manager: "bundler",
        version: "1.1.0",
        requirements: [
          {
            file: "packages/app1/Gemfile",
            requirement: "~> 1.1.0",
            groups: ["default"],
            source: nil
          }
        ],
        directory: "/packages/app1"
      )
    end

    let(:dummy_pkg_a_dir2) do
      Dependabot::Dependency.new(
        name: "dummy-pkg-a",
        package_manager: "bundler",
        version: "1.0.0",
        requirements: [
          {
            file: "packages/app2/Gemfile",
            requirement: "~> 1.0.0",
            groups: ["default"],
            source: nil
          }
        ],
        directory: "/packages/app2"
      )
    end

    let(:dummy_pkg_b_dir1) do
      Dependabot::Dependency.new(
        name: "dummy-pkg-b",
        package_manager: "bundler",
        version: "2.0.0",
        requirements: [
          {
            file: "packages/app1/Gemfile",
            requirement: "~> 2.0.0",
            groups: ["default"],
            source: nil
          }
        ],
        directory: "/packages/app1"
      )
    end

    let(:other_pkg) do
      Dependabot::Dependency.new(
        name: "other-pkg",
        package_manager: "bundler",
        version: "1.0.0",
        requirements: [
          {
            file: "Gemfile",
            requirement: "~> 1.0.0",
            groups: ["default"],
            source: nil
          }
        ],
        directory: "/"
      )
    end

    let(:dependency_groups_config) do
      [
        {
          "name" => "monorepo-deps",
          "rules" => {
            "patterns" => ["dummy-pkg-*"],
            "group-by" => "dependency-name"
          }
        }
      ]
    end

    let(:job) do
      instance_double(
        Dependabot::Job,
        dependency_groups: group_definitions,
        source: source,
        dependencies: nil,
        security_updates_only?: false,
        package_manager: "bundler"
      )
    end

    describe "::from_job_config" do
      it "creates groups with group_by attribute set" do
        expect(dependency_group_engine.dependency_groups.length).to eq(1)
        parent_group = dependency_group_engine.find_group(name: "monorepo-deps")
        expect(parent_group.group_by).to eq("dependency-name")
      end
    end

    describe "#assign_to_groups!" do
      let(:dependencies) { [dummy_pkg_a_dir1, dummy_pkg_a_dir2, dummy_pkg_b_dir1, other_pkg] }

      before do
        dependency_group_engine.assign_to_groups!(dependencies: dependencies)
      end

      it "creates subgroups for each unique dependency name" do
        subgroup_a = dependency_group_engine.find_group(name: "monorepo-deps/dummy-pkg-a")
        subgroup_b = dependency_group_engine.find_group(name: "monorepo-deps/dummy-pkg-b")

        expect(subgroup_a).not_to be_nil
        expect(subgroup_b).not_to be_nil
      end

      it "assigns all instances of a dependency across directories to its subgroup" do
        subgroup_a = dependency_group_engine.find_group(name: "monorepo-deps/dummy-pkg-a")

        expect(subgroup_a.dependencies).to contain_exactly(dummy_pkg_a_dir1, dummy_pkg_a_dir2)
      end

      it "leaves the parent group with no dependencies" do
        parent_group = dependency_group_engine.find_group(name: "monorepo-deps")

        expect(parent_group.dependencies).to be_empty
      end

      it "marks dependencies not matching the parent group pattern as ungrouped" do
        expect(dependency_group_engine.ungrouped_dependencies).to contain_exactly(other_pkg)
      end

      it "does not warn about the empty parent group" do
        # The parent group being empty is expected behavior, not a misconfiguration
        expect(Dependabot.logger).not_to receive(:warn)
        dependency_group_engine.assign_to_groups!(dependencies: dependencies)
      end

      it "sets subgroup rules to target the specific dependency" do
        subgroup_a = dependency_group_engine.find_group(name: "monorepo-deps/dummy-pkg-a")

        expect(subgroup_a.rules["patterns"]).to eq(["dummy-pkg-a"])
      end

      it "preserves parent group applies_to in subgroups" do
        subgroup_a = dependency_group_engine.find_group(name: "monorepo-deps/dummy-pkg-a")

        expect(subgroup_a.applies_to).to eq("version-updates")
      end

      it "preserves group_by in subgroups for correct handled-dependency tracking" do
        subgroup_a = dependency_group_engine.find_group(name: "monorepo-deps/dummy-pkg-a")

        expect(subgroup_a.group_by).to eq("dependency-name")
        expect(subgroup_a.group_by_dependency_name?).to be(true)
      end

      it "does not treat subgroups as parents on subsequent calls despite having group_by set" do
        # Simulate a third directory by calling assign_to_groups! again with a new dep.
        dummy_pkg_a_dir3 = Dependabot::Dependency.new(
          name: "dummy-pkg-a",
          package_manager: "bundler",
          version: "1.1.0",
          requirements: [
            {
              file: "Gemfile",
              requirement: "~> 1.1.0",
              groups: ["default"],
              source: nil
            }
          ],
          directory: "/dir3"
        )
        dependency_group_engine.assign_to_groups!(dependencies: [dummy_pkg_a_dir3])

        # Should reuse the existing subgroup rather than creating a duplicate
        subgroups_a = dependency_group_engine.dependency_groups.select do |g|
          g.name == "monorepo-deps/dummy-pkg-a"
        end
        expect(subgroups_a.length).to eq(1)

        # The existing subgroup should now contain deps from both calls
        expect(subgroups_a.first.dependencies.count { |d| d.name == "dummy-pkg-a" }).to eq(3)

        nested = dependency_group_engine.dependency_groups.select do |g|
          g.name.start_with?("monorepo-deps/dummy-pkg-a/")
        end
        expect(nested).to be_empty
      end
    end

    context "when there are mixed regular groups and group-by groups" do
      let(:dependency_groups_config) do
        [
          {
            "name" => "monorepo-deps",
            "rules" => {
              "patterns" => ["dummy-pkg-*"],
              "group-by" => "dependency-name"
            }
          },
          {
            "name" => "other-deps",
            "rules" => {
              "patterns" => ["other-*"]
            }
          }
        ]
      end

      describe "#assign_to_groups!" do
        let(:dependencies) { [dummy_pkg_a_dir1, dummy_pkg_a_dir2, other_pkg] }

        before do
          dependency_group_engine.assign_to_groups!(dependencies: dependencies)
        end

        it "handles both group types correctly" do
          # Regular group should have its dependencies
          other_group = dependency_group_engine.find_group(name: "other-deps")
          expect(other_group.dependencies).to contain_exactly(other_pkg)

          # Subgroup should be created for the group-by group
          subgroup_a = dependency_group_engine.find_group(name: "monorepo-deps/dummy-pkg-a")
          expect(subgroup_a.dependencies).to contain_exactly(dummy_pkg_a_dir1, dummy_pkg_a_dir2)
        end

        it "does not mark dependencies as ungrouped if they match any group" do
          expect(dependency_group_engine.ungrouped_dependencies).to be_empty
        end
      end
    end
  end
end
