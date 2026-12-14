# typed: false
# frozen_string_literal: true

require "spec_helper"
require "dependabot/dependency"
require "dependabot/dependency_group"
require "dependabot/updater/pattern_specificity_calculator"

RSpec.describe Dependabot::Updater::PatternSpecificityCalculator do
  let(:calculator) { described_class.new }

  # Builds a DependencyGroup instance_double, deriving the typed rule readers
  # (patterns/exclude_patterns/update_types) from the same rules hash so the
  # double matches how DependencyGroup parses its rules. A nil reader means the
  # rule is absent, mirroring DependencyGroup#string_array_rule.
  def group_double(rules:, **attrs)
    instance_double(
      Dependabot::DependencyGroup,
      rules: rules,
      patterns: rules.key?("patterns") ? Array(rules["patterns"]) : nil,
      exclude_patterns: rules.key?("exclude-patterns") ? Array(rules["exclude-patterns"]) : nil,
      update_types: rules.key?("update-types") ? Array(rules["update-types"]) : nil,
      group_by_dependency_name?: rules["group-by"] == "dependency-name",
      **attrs
    )
  end

  describe "#dependency_belongs_to_more_specific_group?" do
    let(:dependency) { create_dependency("docker-compose", "2.0.0") }
    let(:directory) { "/api" }

    let(:generic_group) do
      group_double(
        name: "all-dependencies",
        dependencies: [],
        rules: { "patterns" => ["*"] }
      )
    end

    let(:docker_group) do
      group_double(
        name: "docker-dependencies",
        dependencies: [],
        rules: { "patterns" => ["docker*"] }
      )
    end

    let(:exact_group) do
      group_double(
        name: "exact-docker-compose",
        dependencies: [],
        rules: { "patterns" => ["docker-compose"] }
      )
    end

    let(:explicit_group) do
      group_double(
        name: "explicit-dependencies",
        dependencies: [dependency],
        rules: { "patterns" => ["other*"] }
      )
    end

    let(:all_groups) { [generic_group, docker_group, exact_group, explicit_group] }

    let(:contains_checker) do
      proc do |group, dep, _directory|
        case group
        when generic_group
          true
        when docker_group
          dep.name.start_with?("docker")
        when exact_group
          dep.name == "docker-compose"
        when explicit_group
          group.dependencies.include?(dep)
        else
          false
        end
      end
    end

    it "retains an earlier patternless group's refreshed dependency against a later wildcard" do
      original = create_dependency("docker-compose", "1.0.0")
      current_group = Dependabot::DependencyGroup.new(name: "first", rules: {})
      wildcard_group = Dependabot::DependencyGroup.new(name: "later", rules: { "patterns" => ["*"] })
      current_group.dependencies << original
      checker = proc { |group, dep, _dir| group.contains?(dep) }

      expect(
        calculator.dependency_belongs_to_more_specific_group?(
          wildcard_group, dependency, [current_group, wildcard_group], checker, directory
        )
      ).to be true
    end

    it "assigns patternless dependencies to only the first matching group" do
      first_group = Dependabot::DependencyGroup.new(name: "first", rules: {})
      second_group = Dependabot::DependencyGroup.new(name: "second", rules: {})
      first_group.dependencies << dependency
      checker = proc { |group, dep, _dir| group.contains?(dep) }

      expect(
        calculator.find_most_specific_group_name(
          second_group, dependency, [first_group, second_group], checker, directory, update_type: "minor"
        )
      ).to eq("first")
    end

    context "when current group has universal wildcard pattern" do
      it "returns true when dependency belongs to more specific pattern group" do
        result = calculator.dependency_belongs_to_more_specific_group?(
          generic_group, dependency, all_groups, contains_checker, directory
        )
        expect(result).to be true
      end

      it "returns true when dependency belongs to exact match group" do
        nginx_dep = create_dependency("nginx", "1.21.0")
        nginx_exact_group = group_double(
          name: "nginx-exact",
          dependencies: [],
          rules: { "patterns" => ["nginx"] }
        )

        nginx_contains_checker = proc do |group, dep, _directory|
          case group
          when generic_group
            true
          when nginx_exact_group
            dep.name == "nginx"
          else
            false
          end
        end

        result = calculator.dependency_belongs_to_more_specific_group?(
          generic_group, nginx_dep, [generic_group, nginx_exact_group], nginx_contains_checker, directory
        )
        expect(result).to be true
      end
    end

    context "when dependency is excluded by current group" do
      let(:generic_group) do
        group_double(
          name: "all-dependencies",
          dependencies: [],
          rules: { "patterns" => ["*"], "exclude-patterns" => ["docker-compose"] }
        )
      end

      it "returns false even if other groups would match" do
        result = calculator.dependency_belongs_to_more_specific_group?(
          generic_group, dependency, all_groups, contains_checker, directory
        )
        expect(result).to be false
      end
    end

    context "when other groups restrict update types" do
      let(:docker_group) do
        group_double(
          name: "docker-dependencies",
          dependencies: [],
          rules: { "patterns" => ["docker*"], "update-types" => ["minor"] }
        )
      end

      let(:all_groups) { [generic_group, docker_group] }

      it "ignores more specific group when update_type is not allowed" do
        result = calculator.dependency_belongs_to_more_specific_group?(
          generic_group, dependency, all_groups, contains_checker, directory, update_type: "major"
        )
        expect(result).to be false
      end

      it "considers more specific group when update_type is allowed" do
        result = calculator.dependency_belongs_to_more_specific_group?(
          generic_group, dependency, all_groups, contains_checker, directory, update_type: "minor"
        )
        expect(result).to be true
      end
    end

    context "when other groups have different applies_to" do
      let(:generic_group) do
        group_double(
          name: "all-dependencies",
          dependencies: [],
          applies_to: "version-updates",
          rules: { "patterns" => ["*"] }
        )
      end

      let(:security_group) do
        group_double(
          name: "security-dependencies",
          dependencies: [],
          applies_to: "security-updates",
          rules: { "patterns" => ["docker*"] }
        )
      end

      let(:all_groups) { [generic_group, security_group] }

      let(:contains_checker) do
        proc do |group, dep, _directory|
          case group
          when generic_group
            true
          when security_group
            dep.name.start_with?("docker")
          else
            false
          end
        end
      end

      it "ignores groups with non-matching applies_to" do
        result = calculator.dependency_belongs_to_more_specific_group?(
          generic_group, dependency, all_groups, contains_checker, directory, applies_to: "version-updates"
        )
        expect(result).to be false
      end

      it "considers groups with matching applies_to" do
        result = calculator.dependency_belongs_to_more_specific_group?(
          generic_group, dependency, all_groups, contains_checker, directory, applies_to: "security-updates"
        )
        expect(result).to be true
      end
    end

    context "when current group has specific pattern" do
      it "returns true when dependency belongs to even more specific group" do
        result = calculator.dependency_belongs_to_more_specific_group?(
          docker_group, dependency, all_groups, contains_checker, directory
        )
        expect(result).to be true
      end

      it "returns false when no more specific group exists" do
        redis_dep = create_dependency("redis-client", "0.11.0")
        redis_group = group_double(
          name: "redis-dependencies",
          dependencies: [],
          rules: { "patterns" => ["redis*"] }
        )

        redis_contains_checker = proc do |group, dep, _directory|
          case group
          when generic_group
            true
          when redis_group
            dep.name.start_with?("redis")
          else
            false
          end
        end

        result = calculator.dependency_belongs_to_more_specific_group?(
          redis_group, redis_dep, [generic_group, redis_group], redis_contains_checker, directory
        )
        expect(result).to be false
      end
    end

    context "when current group has exact match pattern" do
      it "returns false when current group is most specific" do
        result = calculator.dependency_belongs_to_more_specific_group?(
          exact_group, dependency, all_groups, contains_checker, directory
        )
        expect(result).to be false
      end
    end

    context "when current group has explicit dependency" do
      it "returns false when dependency is explicitly in the group" do
        result = calculator.dependency_belongs_to_more_specific_group?(
          explicit_group, dependency, all_groups, contains_checker, directory
        )
        expect(result).to be false
      end
    end

    context "when no other group contains the dependency" do
      it "returns false" do
        non_matching_contains_checker = proc { |_group, _dep, _directory| false }

        result = calculator.dependency_belongs_to_more_specific_group?(
          generic_group, dependency, all_groups, non_matching_contains_checker, directory
        )
        expect(result).to be false
      end
    end

    context "when current group has no patterns" do
      let(:no_patterns_group) do
        group_double(
          name: "patch-updates",
          dependencies: [],
          rules: { "update-types" => ["patch"] }
        )
      end

      it "returns false immediately without checking other groups" do
        # This test verifies the early return optimization
        # The contains_checker should never be called since we return early
        contains_checker_spy = proc do |_group, _dep, _directory|
          raise "contains_checker should not be called when group has no patterns"
        end

        result = calculator.dependency_belongs_to_more_specific_group?(
          no_patterns_group, dependency, all_groups, contains_checker_spy, directory
        )
        expect(result).to be false
      end

      it "returns false when group has nil patterns" do
        nil_patterns_group = group_double(
          name: "nil-patterns",
          dependencies: [],
          rules: { "patterns" => nil, "update-types" => ["patch"] }
        )

        result = calculator.dependency_belongs_to_more_specific_group?(
          nil_patterns_group, dependency, all_groups, contains_checker, directory
        )
        expect(result).to be false
      end

      it "returns false when group has empty patterns array" do
        empty_patterns_group = group_double(
          name: "empty-patterns",
          dependencies: [],
          rules: { "patterns" => [], "update-types" => ["patch"] }
        )

        result = calculator.dependency_belongs_to_more_specific_group?(
          empty_patterns_group, dependency, all_groups, contains_checker, directory
        )
        expect(result).to be false
      end
    end

    context "with complex pattern hierarchy" do
      let(:multi_wildcard_group) do
        group_double(
          name: "multi-wildcard",
          dependencies: [],
          rules: { "patterns" => ["*docker*"] }
        )
      end

      let(:prefix_group) do
        group_double(
          name: "prefix-group",
          dependencies: [],
          rules: { "patterns" => ["docker*"] }
        )
      end

      let(:complex_groups) { [generic_group, multi_wildcard_group, prefix_group, exact_group] }

      let(:complex_contains_checker) do
        proc do |group, dep, _directory|
          case group
          when generic_group
            true
          when multi_wildcard_group
            dep.name.include?("docker")
          when prefix_group
            dep.name.start_with?("docker")
          when exact_group
            dep.name == "docker-compose"
          else
            false
          end
        end
      end

      it "correctly identifies the most specific group in complex hierarchy" do
        result = calculator.dependency_belongs_to_more_specific_group?(
          multi_wildcard_group, dependency, complex_groups, complex_contains_checker, directory
        )
        expect(result).to be true

        result = calculator.dependency_belongs_to_more_specific_group?(
          prefix_group, dependency, complex_groups, complex_contains_checker, directory
        )
        expect(result).to be true

        result = calculator.dependency_belongs_to_more_specific_group?(
          exact_group, dependency, complex_groups, complex_contains_checker, directory
        )
        expect(result).to be false
      end
    end

    context "with length bonus considerations" do
      let(:short_pattern_group) do
        group_double(
          name: "short-pattern",
          dependencies: [],
          rules: { "patterns" => ["doc*"] }
        )
      end

      let(:long_pattern_group) do
        group_double(
          name: "long-pattern",
          dependencies: [],
          rules: { "patterns" => ["docker-compose*"] }
        )
      end

      let(:length_groups) { [short_pattern_group, long_pattern_group] }

      let(:length_contains_checker) do
        proc do |group, dep, _directory|
          case group
          when short_pattern_group
            dep.name.start_with?("doc")
          when long_pattern_group
            dep.name.start_with?("docker-compose")
          else
            false
          end
        end
      end

      it "prefers longer patterns over shorter ones" do
        result = calculator.dependency_belongs_to_more_specific_group?(
          short_pattern_group, dependency, length_groups, length_contains_checker, directory
        )
        expect(result).to be true
      end
    end

    context "with complex group rules" do
      let(:generic_group) do
        group_double(
          name: "generic",
          dependencies: [],
          applies_to: "version-updates",
          rules: { "patterns" => ["*"] }
        )
      end

      let(:docker_minor_group) do
        group_double(
          name: "docker-minor",
          dependencies: [],
          applies_to: "version-updates",
          rules: { "patterns" => ["docker*"], "update-types" => ["minor"] }
        )
      end

      let(:docker_exact_group) do
        group_double(
          name: "docker-compose-exact",
          dependencies: [],
          applies_to: nil,
          rules: { "patterns" => ["docker-compose"], "update-types" => ["minor"] }
        )
      end

      let(:docker_security_group) do
        group_double(
          name: "docker-security",
          dependencies: [],
          applies_to: "security-updates",
          rules: { "patterns" => ["docker*"], "update-types" => ["minor"] }
        )
      end

      let(:excluded_group) do
        group_double(
          name: "docker-exclude-compose",
          dependencies: [],
          applies_to: "version-updates",
          rules: { "patterns" => ["docker*"], "exclude-patterns" => ["docker-compose"] }
        )
      end

      let(:all_groups) do
        [generic_group, docker_minor_group, docker_exact_group, docker_security_group, excluded_group]
      end

      let(:contains_checker) do
        proc do |group, dep, _directory|
          case group
          when generic_group then true
          when docker_minor_group, docker_security_group, excluded_group
            dep.name.start_with?("docker")
          when docker_exact_group
            dep.name == "docker-compose"
          else
            false
          end
        end
      end

      let(:docker_compose_dep) { create_dependency("docker-compose", "2.0.0") }
      let(:docker_tool_dep) { create_dependency("docker-tool", "1.0.0") }

      it "prefers the most specific allowed group for minor version updates" do
        result = calculator.dependency_belongs_to_more_specific_group?(
          generic_group,
          docker_compose_dep,
          all_groups,
          contains_checker,
          directory,
          update_type: "minor",
          applies_to: "version-updates"
        )
        expect(result).to be true # exact > prefix > generic
      end

      it "ignores more specific groups when update_type is not allowed" do
        result = calculator.dependency_belongs_to_more_specific_group?(
          generic_group,
          docker_compose_dep,
          all_groups,
          contains_checker,
          directory,
          update_type: "major",
          applies_to: "version-updates"
        )
        expect(result).to be false
      end

      it "respects applies_to when selecting security groups" do
        result = calculator.dependency_belongs_to_more_specific_group?(
          generic_group,
          docker_tool_dep,
          all_groups,
          contains_checker,
          directory,
          update_type: "minor",
          applies_to: "security-updates"
        )
        expect(result).to be true
      end

      it "respects exclusions on candidate groups" do
        result = calculator.dependency_belongs_to_more_specific_group?(
          excluded_group,
          docker_compose_dep,
          all_groups,
          contains_checker,
          directory,
          update_type: "minor",
          applies_to: "version-updates"
        )
        expect(result).to be false
      end
    end

    context "when a later catch-all group also contains the dependency" do
      let(:dependency) { create_dependency("@aws-sdk/client-dynamodb", "3.1000.0") }
      let(:aws_group) do
        group_double(
          name: "aws",
          dependencies: [],
          rules: { "patterns" => ["@aws-sdk/*"] }
        )
      end
      let(:minor_and_patch_group) do
        group_double(
          name: "minor-and-patch-updates",
          dependencies: [],
          rules: { "dependency-type" => "production", "update-types" => %w(minor patch) }
        )
      end
      let(:contains_checker) do
        proc do |group, _dep, _directory|
          [aws_group, minor_and_patch_group].include?(group)
        end
      end

      it "keeps the dependency in the first matching group" do
        result = calculator.dependency_belongs_to_more_specific_group?(
          aws_group,
          dependency,
          [aws_group, minor_and_patch_group],
          contains_checker,
          directory,
          update_type: "minor"
        )

        expect(result).to be false
      end
    end

    context "when a patternless group's parsed and refreshed dependencies have different directories" do
      let(:parsed_dependency) do
        Dependabot::Dependency.new(
          name: "docker-compose",
          version: "1.0.0",
          package_manager: "bundler",
          requirements: []
        )
      end
      let(:refreshed_dependency) do
        Dependabot::Dependency.new(
          name: "docker-compose",
          version: "2.0.0",
          package_manager: "bundler",
          requirements: [],
          directory: "/api"
        )
      end
      let(:patternless_group) do
        Dependabot::DependencyGroup.new(
          name: "minor-and-patch",
          rules: { "update-types" => %w(minor patch) }
        )
      end
      let(:wildcard_group) do
        Dependabot::DependencyGroup.new(name: "all", rules: { "patterns" => ["*"] })
      end
      let(:contains_checker) { proc { |group, dep, _directory| group.contains?(dep) } }

      it "recognizes the earlier group as the dependency's owner" do
        patternless_group.dependencies << parsed_dependency

        result = calculator.dependency_belongs_to_more_specific_group?(
          wildcard_group,
          refreshed_dependency,
          [patternless_group, wildcard_group],
          contains_checker,
          "/api",
          update_type: "minor"
        )

        expect(result).to be true
      end

      it "uses the refreshed dependency directory before the current directory" do
        patternless_group.dependencies << parsed_dependency

        result = calculator.dependency_belongs_to_more_specific_group?(
          wildcard_group,
          refreshed_dependency,
          [patternless_group, wildcard_group],
          contains_checker,
          "/another-directory",
          update_type: "minor"
        )

        expect(result).to be true
      end
    end

    context "when a generated name subgroup overlaps a patternless group" do
      let(:parsed_dependency) do
        Dependabot::Dependency.new(
          name: "example",
          version: "1.0.0",
          package_manager: "bundler",
          requirements: [],
          directory: "/api"
        )
      end
      let(:updated_dependency) do
        Dependabot::Dependency.new(
          name: "example",
          version: "2.0.0",
          package_manager: "bundler",
          requirements: [],
          directory: "/api"
        )
      end
      let(:parent_group) do
        Dependabot::DependencyGroup.new(
          name: "per-dependency",
          rules: { "group-by" => "dependency-name", "patterns" => ["*"], "update-types" => ["minor"] }
        )
      end
      let(:catch_all_group) do
        Dependabot::DependencyGroup.new(
          name: "minor-and-patch",
          rules: { "update-types" => %w(minor patch) }
        )
      end
      let(:subgroup) do
        Dependabot::DependencyGroup.new(
          name: "per-dependency/example",
          rules: {
            "group-by" => "dependency-name",
            "patterns" => ["example"],
            "update-types" => ["minor"]
          }
        )
      end
      let(:groups) { [parent_group, catch_all_group, subgroup] }
      let(:contains_checker) { proc { |group, dep, _directory| group.contains?(dep) } }

      it "keeps minor updates in the generated subgroup instead of the catch-all" do
        catch_all_group.dependencies << parsed_dependency
        subgroup.dependencies << parsed_dependency

        expect(
          calculator.dependency_belongs_to_more_specific_group?(
            catch_all_group,
            updated_dependency,
            groups,
            contains_checker,
            "/api",
            update_type: "minor"
          )
        ).to be true
        expect(
          calculator.dependency_belongs_to_more_specific_group?(
            subgroup,
            updated_dependency,
            groups,
            contains_checker,
            "/api",
            update_type: "minor"
          )
        ).to be false
      end

      it "does not let a patternless member outrank a matching pattern" do
        wildcard_group = Dependabot::DependencyGroup.new(name: "all", rules: { "patterns" => ["*"] })
        exact_group = Dependabot::DependencyGroup.new(name: "exact", rules: { "patterns" => ["example"] })
        catch_all_group.dependencies << updated_dependency

        owner_name = calculator.find_most_specific_group_name(
          wildcard_group,
          updated_dependency,
          [wildcard_group, catch_all_group, exact_group],
          contains_checker,
          "/api",
          update_type: "minor"
        )

        expect(owner_name).to eq("exact")
      end
    end

    context "when many subgroups cannot accept the update type" do
      let(:current_group) do
        Dependabot::DependencyGroup.new(name: "all", rules: { "patterns" => ["*"] })
      end
      let(:irrelevant_subgroups) do
        Array.new(20) do |index|
          Dependabot::DependencyGroup.new(
            name: "per-dependency/target-#{index}",
            rules: {
              "group-by" => "dependency-name",
              "patterns" => ["docker-compose"],
              "update-types" => ["major"]
            }
          )
        end
      end

      it "checks update-type compatibility before resolving subgroup parents" do
        groups = [current_group, *irrelevant_subgroups]
        contains_checker = proc { |group, dep, _directory| group.contains?(dep) }
        parent_lookups = 0
        allow(calculator).to receive(:parent_group_for).and_wrap_original do |original, *args|
          parent_lookups += 1
          original.call(*args)
        end

        calculator.find_most_specific_group_name(
          current_group,
          dependency,
          groups,
          contains_checker,
          directory,
          update_type: "minor"
        )

        expect(parent_lookups).to eq(2)
      end
    end
  end

  private

  def create_dependency(name, version)
    instance_double(
      Dependabot::Dependency,
      name: name,
      version: version,
      directory: "/api"
    )
  end
end
