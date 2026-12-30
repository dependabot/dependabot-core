# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/dependency_file"
require "dependabot/npm_and_yarn/constraint_helper"
require "dependabot/npm_and_yarn/helpers"
require "dependabot/npm_and_yarn/npm_package_manager"
require "dependabot/npm_and_yarn/shrinkwrap_compatibility"

module Dependabot
  module NpmAndYarn
    # An `engines.npm` range selects the newest supported npm it allows, which may not run on the job's Node.js
    # (e.g. `>=9.6.7` selects npm 12 on Node.js 18) or may not support the project's shrinkwrap. Narrow the selection
    # to a compatible npm within the range. Exact pins and ranges with no Node.js-compatible npm are left as is.
    module NpmEnginesCompatibility
      extend T::Sig

      sig do
        params(
          engines_constraint: String,
          selected_version: String,
          node_version: T.nilable(String),
          lockfile: T.nilable(DependencyFile)
        ).returns(String)
      end
      def self.version(engines_constraint, selected_version, node_version, lockfile)
        version = node_compatible_version(engines_constraint, selected_version, node_version)
        return version unless lockfile&.name&.end_with?(NpmPackageManager::SHRINKWRAP_LOCKFILE_NAME)

        ShrinkwrapCompatibility.engines_version(engines_constraint, version)
      end

      sig do
        params(engines_constraint: String, selected_version: String, node_version: T.nilable(String)).returns(String)
      end
      def self.node_compatible_version(engines_constraint, selected_version, node_version)
        return selected_version if runs_on_node?(selected_version, node_version)

        compatible_versions = NpmPackageManager::SUPPORTED_VERSIONS.select do |version|
          runs_on_node?(version.to_s, node_version)
        end
        compatible = ConstraintHelper.find_highest_version_from_constraint_expression(
          engines_constraint, compatible_versions
        )
        compatible && runs_on_node?(compatible, node_version) ? compatible : selected_version
      end
      private_class_method :node_compatible_version

      sig { params(npm_version: String, node_version: T.nilable(String)).returns(T::Boolean) }
      def self.runs_on_node?(npm_version, node_version)
        Helpers.npm_major_for_node(npm_version.to_i, node_version) == npm_version.to_i
      end
      private_class_method :runs_on_node?
    end
  end
end
