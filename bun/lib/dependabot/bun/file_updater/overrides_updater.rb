# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"

require "dependabot/bun/file_parser"
require "dependabot/bun/file_updater"
require "dependabot/bun/file_updater/json_object_members"
require "dependabot/bun/update_checker/requirements_updater"
require "dependabot/package/npm_package_json"

module Dependabot
  module Bun
    class FileUpdater < Dependabot::FileUpdaters::Base
      # An entry in "overrides" or "resolutions" decides which version of a dependency
      # Bun installs, even if no manifest declares that dependency.
      class OverridesUpdater
        extend T::Sig

        sig { params(dependency: Dependabot::Dependency, path: String).void }
        def initialize(dependency:, path:)
          @dependency = dependency
          @path = path
        end

        sig { params(content: String).returns(String) }
        def updated_content(content)
          replace(content) { |override| updated_override(override) }
        end

        # Bun keeps a locked version that an override allows, even if it's asked for another
        # one. While it installs the update, let the override only allow the new version.
        sig { params(content: String).returns(String) }
        def pinned_content(content)
          replace(content) do |override|
            allows?(updated_override(override), @dependency.version) ? T.must(@dependency.version) : override
          end
        end

        private

        # An override that is limited to one parent can have the same name, so find the entries by their position.
        sig { params(content: String, _block: T.proc.params(override: String).returns(String)).returns(String) }
        def replace(content, &_block)
          manifest = Dependabot::Package::NpmPackageJson.new(T.cast(JSON.parse(content), Object), @path)
          overrides = FileParser.overrides(manifest).fetch(@dependency.name, {})
          overrides.each_with_object(content.dup) do |(key, override), updated|
            fields = JsonObjectMembers.objects(updated, T.must(updated.index("{")))
            section = T.must(fields["overrides"] || fields["resolutions"])
            range = T.must(JsonObjectMembers.strings(updated, section.begin)[key])
            updated[range] = JSON.generate(yield(override))
          end
        end

        # An override can repeat the declared requirement. Any other only changes if it rules out the new version.
        sig { params(override: String).returns(String) }
        def updated_override(override)
          return override if @dependency.metadata_boolean(:bun_lockfile_only)
          return override unless allows?(override, @dependency.previous_version)

          index = @dependency.previous_requirements&.index { |req| req.requirement == override }
          updated = index ? @dependency.requirements[index] : bumped(override)
          requirement = updated&.requirement_string
          requirement && allows?(requirement, @dependency.version) ? requirement : override
        end

        sig { params(override: String).returns(T.nilable(Dependabot::DependencyRequirement)) }
        def bumped(override)
          UpdateChecker::RequirementsUpdater.new(
            requirements: [Dependabot::DependencyRequirement.create(requirement: override)],
            updated_source: nil,
            latest_resolvable_version: @dependency.version,
            update_strategy: RequirementsUpdateStrategy::BumpVersionsIfNecessary
          ).updated_requirements.first
        end

        sig { params(requirement: String, version: T.nilable(String)).returns(T::Boolean) }
        def allows?(requirement, version)
          return false unless Version.correct?(version)

          Requirement.requirements_array(requirement).any? { |range| range.satisfied_by?(Version.new(version)) }
        rescue Gem::Requirement::BadRequirementError
          false
        end
      end
    end
  end
end
