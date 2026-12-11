# typed: strict
# frozen_string_literal: true

################################################################################
# Helm Chart.yaml dependency constraints use SemVer ranges (Masterminds), the  #
# same family npm uses. This mirrors                                           #
# Dependabot::NpmAndYarn::UpdateChecker::RequirementsUpdater, scoped to the     #
# three strategies Helm supports, with the git-source / JSR branches removed.   #
################################################################################

require "sorbet-runtime"

require "dependabot/dependency_requirement"
require "dependabot/helm/requirement"
require "dependabot/helm/update_checker"
require "dependabot/helm/version"
require "dependabot/requirements_update_strategy"

module Dependabot
  module Helm
    class UpdateChecker
      class RequirementsUpdater
        extend T::Sig

        # Possessive quantifiers (++) keep these linear on pathological input
        # (no catastrophic/polynomial backtracking) while matching identically
        # to the greedy forms for real version constraints. The trailing group
        # consumes an optional '+<build metadata/digest>' suffix so rewrites
        # replace it wholesale instead of leaving a stale suffix behind
        # (e.g. "1.2.3+old" -> "1.5.0", not "1.5.0+old").
        VERSION_REGEX = /[0-9]++(?:\.[A-Za-z0-9\-_]++)*+(?:\+[A-Za-z0-9\-_.]++)?/
        SEPARATOR = /(?<=[a-zA-Z0-9*])[\s|]++(?![\s|-])/
        # The version attached to an upper comparator (`<`/`<=`) or a hyphen
        # endpoint — the bound that widening moves.
        UPPER_COMPARATOR_REGEX = /<=?\s*(v?#{VERSION_REGEX})/
        HYPHEN_UPPER_REGEX = /\s-\s+(v?#{VERSION_REGEX})/
        ALLOWED_UPDATE_STRATEGIES = T.let(
          [
            RequirementsUpdateStrategy::LockfileOnly,
            RequirementsUpdateStrategy::WidenRanges,
            RequirementsUpdateStrategy::BumpVersions,
            RequirementsUpdateStrategy::BumpVersionsIfNecessary
          ].freeze,
          T::Array[Dependabot::RequirementsUpdateStrategy]
        )

        sig do
          params(
            requirements: T::Array[Dependabot::DependencyRequirement],
            update_strategy: Dependabot::RequirementsUpdateStrategy,
            latest_resolvable_version: T.nilable(T.any(String, Gem::Version))
          ).void
        end
        def initialize(requirements:, update_strategy:, latest_resolvable_version:)
          @requirements = requirements
          @update_strategy = update_strategy

          check_update_strategy

          return unless latest_resolvable_version

          @latest_resolvable_version = T.let(
            ImageTag.new(latest_resolvable_version),
            Dependabot::Version
          )
        end

        sig { returns(T::Array[Dependabot::DependencyRequirement]) }
        def updated_requirements
          return requirements if update_strategy.lockfile_only?

          requirements.map do |req|
            next req unless latest_resolvable_version

            requirement = req.requirement_string
            next req unless requirement
            # Leave dist-tags / non-numeric leading tokens untouched.
            next req if requirement.match?(/^([A-Za-uw-z]|v[^\d])/)

            case update_strategy
            when RequirementsUpdateStrategy::WidenRanges then widen_requirement(req)
            when RequirementsUpdateStrategy::BumpVersions then update_version_requirement(req)
            when RequirementsUpdateStrategy::BumpVersionsIfNecessary
              update_version_requirement_if_needed(req)
            else raise "Unexpected update strategy: #{update_strategy}"
            end
          end
        end

        private

        sig { returns(T::Array[Dependabot::DependencyRequirement]) }
        attr_reader :requirements

        sig { returns(Dependabot::RequirementsUpdateStrategy) }
        attr_reader :update_strategy

        sig { returns(T.nilable(Dependabot::Version)) }
        attr_reader :latest_resolvable_version

        sig { void }
        def check_update_strategy
          return if ALLOWED_UPDATE_STRATEGIES.include?(update_strategy)

          raise "Unknown update strategy: #{update_strategy}"
        end

        sig { params(req: Dependabot::DependencyRequirement).returns(Dependabot::DependencyRequirement) }
        def update_version_requirement(req)
          current_requirement = T.must(req.requirement_string)
          return req if current_requirement.strip == ""

          if current_requirement.match?(/(<|-\s)/i)
            # Check every OR alternative, not just the first — a later branch may
            # already permit the latest version.
            return req if ruby_requirements(current_requirement).any? { |r| r.satisfied_by?(latest_resolvable_version) }

            updated_req = update_range_requirement(current_requirement)
            return Dependabot::DependencyRequirement.create(req.merge(requirement: updated_req))
          end

          # Strict lower-bound (`>`) and not-equal (`!=`) constraints are already
          # permitted by the resolved version, so leave them untouched. Rewriting
          # the numeric part would exclude the very version we want
          # (`>1.0.0` -> `>2.0.0`, `!=1.0.0` -> `!=2.0.0`) and drop any sibling
          # comparators.
          if current_requirement.match?(/!=|(?<![<>=])>(?!=)/) &&
             ruby_requirements(current_requirement).any? { |r| r.satisfied_by?(latest_resolvable_version) }
            return req
          end

          reqs = current_requirement.strip.split(SEPARATOR).map(&:strip)
          Dependabot::DependencyRequirement.create(
            req.merge(requirement: update_version_string(T.must(reqs.first)))
          )
        end

        # Blank, or already permitted by the resolved version, under any strategy.
        sig { params(req: Dependabot::DependencyRequirement).returns(T::Boolean) }
        def already_satisfied?(req)
          current_requirement = T.must(req.requirement_string)
          return true if current_requirement.strip == ""

          ruby_requirements(current_requirement).any? { |r| r.satisfied_by?(latest_resolvable_version) }
        end

        sig { params(req: Dependabot::DependencyRequirement).returns(Dependabot::DependencyRequirement) }
        def update_version_requirement_if_needed(req)
          return req if already_satisfied?(req)

          update_version_requirement(req)
        end

        sig { params(req: Dependabot::DependencyRequirement).returns(Dependabot::DependencyRequirement) }
        def widen_requirement(req)
          return req if already_satisfied?(req)

          current_requirement = T.must(req.requirement_string)
          reqs = current_requirement.strip.split(SEPARATOR).map(&:strip)

          updated_requirement =
            if reqs.any? { |r| r.match?(/(<|-\s)/i) }
              update_range_requirement(current_requirement)
            elsif reqs.one?
              update_version_string(current_requirement)
            else
              # An OR of caret/tilde/exact alternatives, none of which permit the
              # latest version: widen by adding a new alternative rather than
              # rewriting the authored ones (npm's widen_ranges behavior).
              "#{current_requirement} || ^#{latest_resolvable_version}"
            end

          Dependabot::DependencyRequirement.create(req.merge(requirement: updated_requirement))
        end

        sig { params(requirement_string: String).returns(T::Array[Helm::Requirement]) }
        def ruby_requirements(requirement_string)
          Helm::Requirement.requirements_array(requirement_string)
        end

        sig { params(req_string: String).returns(String) }
        def update_range_requirement(req_string)
          range_requirements =
            req_string.split(SEPARATOR).select { |r| r.match?(/<|(\s++-\s++)/) }

          if range_requirements.one?
            range_requirement = T.must(range_requirements.first)
            versions = range_requirement.scan(VERSION_REGEX)
            # The bound to move is the operand of `<`/`<=` (or the hyphen
            # endpoint), NOT the numerically-largest token — a comma-AND `!=`
            # operand can be larger (e.g. "!=9.0.0,<2.0.0"). Substitute the
            # *original* matched text, not the parsed version's normalized
            # #to_s: Helm::Version normalizes "2.0.0-rc1" to "2.0.0", so subbing
            # the normalized form would match the wrong span and leave a stale
            # suffix ("<3.0.0-rc1"). Fall back to the max token only if neither
            # an upper comparator nor a hyphen endpoint is present.
            original_upper = T.cast(
              range_requirement[UPPER_COMPARATOR_REGEX, 1] ||
                range_requirement[HYPHEN_UPPER_REGEX, 1] ||
                T.must(versions.max_by { |v| version_class.new(v.to_s) }),
              String
            )
            upper_bound_prefix = original_upper.start_with?("v") ? "v" : ""
            new_upper_bound = "#{upper_bound_prefix}#{update_greatest_version(
              version_class.new(original_upper).to_s,
              T.must(latest_resolvable_version)
            )}"

            # Anchor the substitution to the upper-bound operator (`<`/`<=`) or
            # hyphen so it can't replace an earlier lower-bound operand that
            # happens to share the same version string.
            req_string.sub(/(<=?\s*|\s-\s+)#{Regexp.escape(original_upper)}/) do
              "#{Regexp.last_match(1)}#{new_upper_bound}"
            end
          else
            req_string + " || ^#{T.must(latest_resolvable_version)}"
          end
        end

        sig { params(req_string: String).returns(String) }
        def update_version_string(req_string)
          latest = T.must(latest_resolvable_version).to_s.delete_prefix("v")
          req_string
            .sub(VERSION_REGEX) do |old_version|
              if old_version.match?(/\d-/) || latest.match?(/\d-/)
                latest
              else
                old_parts = old_version.split(".")
                new_parts = latest.split(".")
                # Iterate the authored segments so the constraint's shape is
                # preserved even when the latest version has fewer segments
                # (e.g. "1.2.x" + latest "4.5" -> "4.5.x", not "4.5").
                old_parts.map.with_index do |old, i|
                  # Preserve an authored wildcard segment, keeping its case
                  # ("1.x" -> "4.x", "1.X" -> "4.X").
                  old.match?(/\A[xX]/) ? old : (new_parts[i] || "0")
                end.join(".")
              end
            end
        end

        sig { params(old_version: String, version_to_be_permitted: Dependabot::Version).returns(String) }
        def update_greatest_version(old_version, version_to_be_permitted)
          version = version_class.new(old_version)
          version = version.release if version.prerelease?

          index_to_update =
            version.segments.map.with_index { |seg, i| T.cast(seg, Integer).zero? ? 0 : i }.max || 0

          version.segments.map.with_index do |_, index|
            segment_value =
              if index < index_to_update
                permitted_segment(version_to_be_permitted, index)
              elsif index == index_to_update
                permitted_segment(version_to_be_permitted, index) + 1
              else
                0
              end
            segment_value.to_s
          end.join(".")
        end

        # A version segment as an Integer, treating missing trailing segments as
        # 0 (the permitted version may have fewer segments than the old bound).
        sig { params(version: Dependabot::Version, index: Integer).returns(Integer) }
        def permitted_segment(version, index)
          seg = version.segments[index]
          seg.nil? ? 0 : T.cast(seg, Integer)
        end

        sig { returns(T.class_of(Helm::Version)) }
        def version_class
          Helm::Version
        end
      end
    end
  end
end
