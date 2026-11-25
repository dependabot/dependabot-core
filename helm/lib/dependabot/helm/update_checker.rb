# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "dependabot/update_checkers"
require "dependabot/update_checkers/base"
require "dependabot/errors"
require "dependabot/requirements_update_strategy"
require "dependabot/helm/version"
require "dependabot/helm/requirement"
require "dependabot/docker/requirement"
require "dependabot/shared/utils/credentials_finder"
require "dependabot/shared_helpers"
require "excon"
require "yaml"
require "json"
require "dependabot/helm/helpers"

module Dependabot
  module Helm
    # ClassLength is disabled to match sibling ecosystems' update checkers
    # (npm_and_yarn and bun disable it on the same class). The version-fetching
    # helpers already delegate to update_checker/latest_version_resolver;
    # further extraction would fragment the update-decision flow.
    class UpdateChecker < Dependabot::UpdateCheckers::Base # rubocop:disable Metrics/ClassLength
      extend T::Sig

      class OciTagScanResult < T::Struct
        const :version, T.nilable(Gem::Version)
      end

      class OciTagVersion < T::Struct
        const :release_segments, T::Array[Integer]
        const :prerelease, T.nilable(T::Array[T.any(Integer, String)])
      end

      MAX_OCI_TAGS_TO_CHECK = 150
      OCI_MANIFEST_MEDIA_TYPES = %w(
        application/vnd.oci.image.manifest.v1+json
        application/vnd.docker.distribution.manifest.v2+json
      ).freeze
      OCI_TAG_VERSION = /
        \A
        v?
        (?<release>\d+(?:\.\d+)*)
        (?:-?(?<prerelease>[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?
        (?:\+[^+]+)?
        \z
        \z
      /x
      OCI_VERSION_REQUIREMENT = /
        \A
        (?<operator>>=|>|~>|<=|<|!=|=|\^|~)?
        \s*
        (?<version>v?\d+(?:\.\d+)*(?:\.(?:[xX*](?:\.[xX*])*)|-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?)
        \z
      /x
      OCI_VERSION_LOWER_BOUND_OPERATORS = %w(>= > ~> = ^ ~).freeze

      require_relative "update_checker/latest_version_resolver"
      require_relative "update_checker/requirements_updater"

      sig { override.returns(T.nilable(T.any(String, Gem::Version))) }
      def latest_version
        @latest_version ||= T.let(fetch_latest_version, T.nilable(T.any(String, Gem::Version)))
      end

      sig { override.returns(T.nilable(T.any(String, Gem::Version))) }
      def latest_resolvable_version
        latest_version
      end

      sig { override.returns(T.nilable(String)) }
      def latest_resolvable_version_with_no_unlock
        dependency.version
      end

      sig { override.returns(T::Array[Dependabot::DependencyRequirement]) }
      def updated_requirements
        return dependency.requirements unless latest_version

        dependency.requirements.map do |req|
          case req.metadata_symbol("type")
          when nil then req
          when :helm_chart then updated_chart_requirement(req)
          else
            Dependabot::DependencyRequirement.create(
              req.merge(requirement: latest_version.to_s)
            ) # image deps: exact overwrite
          end
        end
      end

      private

      # Helm stores each occurrence's constraint in the requirement's
      # source[:tag], not the requirement field (the shared parser leaves it
      # nil). Feed that constraint through the RequirementsUpdater so
      # versioning-strategy is honored. When no strategy is set we default to
      # BumpVersions, which preserves the authored operator and bumps the floor
      # (e.g. `^1.0.0` -> `^1.0.5`); exact pins stay exact (`1.0.0` -> `1.5.0`).
      sig { params(req: Dependabot::DependencyRequirement).returns(Dependabot::DependencyRequirement) }
      def updated_chart_requirement(req)
        current_constraint = chart_constraint_for(req)
        synthetic = Dependabot::DependencyRequirement.create(req.merge(requirement: current_constraint))
        latest = T.must(latest_version).to_s
        return synthetic unless chart_version_is_newer_for_constraint?(latest, current_constraint) &&
                                chart_constraint_allows_prerelease?(latest, current_constraint)

        T.must(
          RequirementsUpdater.new(
            requirements: [synthetic],
            update_strategy: resolved_update_strategy,
            latest_resolvable_version: latest
          ).updated_requirements.first
        )
      end

      # The authored constraint for a single requirement. Prefer the
      # requirement's own source[:tag] over dependency.version, since
      # DependencySet may merge several same-named occurrences (different files
      # or ranges) into one dependency with a single combined version.
      sig { params(req: Dependabot::DependencyRequirement).returns(String) }
      def chart_constraint_for(req)
        (req.requirement || req.source_string("tag") || dependency.version).to_s
      end

      sig { returns(Dependabot::RequirementsUpdateStrategy) }
      def resolved_update_strategy
        requirements_update_strategy || RequirementsUpdateStrategy::BumpVersions
      end

      # Overrides Base#current_version. For chart deps the Chart.yaml constraint
      # lives in dependency.version, which may be a range with no single version;
      # we anchor on its lower bound so candidate filtering has a concrete
      # baseline. Non-chart deps (docker images) keep the base behavior.
      sig { override.returns(T.nilable(Dependabot::Version)) }
      def current_version
        return super unless dependency_type == :helm_chart

        @current_version ||= T.let(chart_anchor_version, T.nilable(Dependabot::Version))
      end

      # A concrete version to anchor candidate filtering on. A dependency may
      # merge several same-named occurrences with different constraints, so anchor
      # on the *lowest* occurrence — otherwise a higher-floored occurrence would
      # gate out a release that a lower one still needs updated to.
      sig { returns(Dependabot::Version) }
      def chart_anchor_version
        T.must(chart_constraints.map { |constraint| anchor_for_constraint(constraint) }.min)
      end

      sig { returns(T::Array[String]) }
      def chart_constraints
        constraints = dependency.requirements
                                .select { |r| r.metadata_symbol("type") == :helm_chart }
                                .map { |r| chart_constraint_for(r) }
        constraints.empty? ? [dependency.version.to_s] : constraints
      end

      sig { returns(String) }
      def chart_semver_anchor
        anchors = chart_constraints.map { |constraint| chart_constraint_lower_bound(constraint) }
        anchors.min { |left, right| compare_oci_tag_versions(left, right) } || "0"
      end

      sig { params(constraint: String).returns(String) }
      def chart_constraint_lower_bound(constraint)
        branches = constraint.gsub(/\+[^,\s|]+/, "").split(Helm::Requirement::OR_SEPARATOR)
        floors = branches.map { |branch| branch_effective_lower_bound(branch) }
        return "0" if floors.empty? || floors.any?(&:nil?)

        T.must(floors.min { |left, right| compare_oci_tag_versions(T.must(left), T.must(right)) })
      end

      sig { params(branch: String).returns(T.nilable(String)) }
      def branch_effective_lower_bound(branch)
        versions = constraint_versions(branch)
        return versions.max { |left, right| compare_oci_tag_versions(left, right) } unless versions.empty?

        parsed_requirement = Helm::Requirement.requirements_array(branch).first
        parsed_requirement && branch_lower_bound(parsed_requirement)&.to_s
      end

      sig { params(branch: String).returns(T::Array[String]) }
      def constraint_versions(branch)
        lower_bound = branch.split(/\s+-\s+/, 2).first
        terms = T.must(lower_bound).split(Helm::Requirement::AND_SEPARATOR)
        terms.flat_map { |term| term.split(",") }.filter_map do |term|
          match = term.strip.match(OCI_VERSION_REQUIREMENT)
          next unless match

          operator = match[:operator]
          next unless operator.nil? || OCI_VERSION_LOWER_BOUND_OPERATORS.include?(operator)

          version = T.must(match[:version])
          next version unless version.match?(/\Av?\d+(?:\.\d+)*\.[xX*](?:\.[xX*])*\z/)

          wildcard_oci_lower_bound(operator, version)
        end
      end

      sig { params(operator: T.nilable(String), version: String).returns(String) }
      def wildcard_oci_lower_bound(operator, version)
        parts = version.delete_prefix("v").split(".").take_while { |part| part.match?(/\A\d+\z/) }.map(&:to_i)
        parts[-1] = T.must(parts[-1]) + 1 if operator == ">"
        (parts + [0, 0, 0]).first(3).join(".")
      end

      sig { params(version: String).returns(T::Boolean) }
      def chart_version_is_newer?(version)
        compare_oci_tag_versions(version, chart_semver_anchor).positive?
      end

      sig { params(version: String, constraint: String).returns(T::Boolean) }
      def chart_version_is_newer_for_constraint?(version, constraint)
        compare_oci_tag_versions(version, chart_constraint_lower_bound(constraint)).positive?
      end

      sig { params(version: String, constraint: String).returns(T::Boolean) }
      def chart_constraint_allows_prerelease?(version, constraint)
        candidate = parse_oci_tag_version(version)
        return true unless candidate.prerelease

        has_prerelease_constraints = chart_constraints.any? do |chart_constraint|
          chart_constraint_prerelease_versions(chart_constraint).any?
        end
        return true unless has_prerelease_constraints

        chart_constraint_prerelease_versions(constraint).any? do |anchor_version|
          anchor = parse_oci_tag_version(anchor_version)
          same_oci_release_segments?(anchor.release_segments, candidate.release_segments)
        end
      end

      sig { params(left: T::Array[Integer], right: T::Array[Integer]).returns(T::Boolean) }
      def same_oci_release_segments?(left, right)
        [left.length, right.length].max.times.all? do |index|
          left.fetch(index, 0) == right.fetch(index, 0)
        end
      end

      sig { params(constraint: String).returns(T::Array[String]) }
      def chart_constraint_prerelease_versions(constraint)
        branches = constraint.gsub(/\+[^,\s|]+/, "").split(Helm::Requirement::OR_SEPARATOR)
        versions = branches.flat_map { |branch| constraint_versions(branch) }
        versions.select do |version|
          parse_oci_tag_version(version).prerelease
        end
      end

      # Anchors a single constraint on a concrete version. Single/lenient forms
      # (^1.0.0, ~1.2.0, 1.0.0) parse directly; comparator/hyphen/OR ranges do
      # not, so anchor on the lowest lower bound the Requirement parser reports
      # (0 when the constraint has no lower bound, e.g. "<2.0.0").
      sig { params(raw: String).returns(Dependabot::Version) }
      def anchor_for_constraint(raw)
        # A comparator/hyphen/OR constraint has no single version, and
        # version_class.new would silently mis-read it ("<2.0.0" -> 2.0.0), so
        # route those to the parser's lower bound.
        return min_bound_anchor(raw) if raw.match?(/[<>]|!=|\s-\s|\|\|/)

        begin
          version_class.new(raw)
        rescue StandardError
          min_bound_anchor(raw)
        end
      end

      # The lowest lower-bound version across the constraint's OR branches, or 0
      # when any branch has no lower bound (that branch permits arbitrarily low
      # versions, e.g. "<=2.0.0 || >=10.0.0"). Re-wrapped as a Helm::Version —
      # min_version yields a base Dependabot::Version, but Helm::Version#<=> only
      # accepts Helm operands.
      sig { params(raw: String).returns(Dependabot::Version) }
      def min_bound_anchor(raw)
        floors = Helm::Requirement.requirements_array(raw).map { |req| branch_lower_bound(req) }
        # A nil floor means some OR branch permits arbitrarily low versions
        # (an upper-only or exclusion branch), so anchor at 0.
        return version_class.new("0") if floors.any?(&:nil?)

        floor = floors.min
        floor ? version_class.new(floor.to_s) : version_class.new("0")
      end

      # The lowest version an OR branch permits: its >=/>/~> lower bound, or an
      # exact (=) pin's version. Nil when the branch has no lower bound (</<=/!=).
      sig { params(req: Dependabot::Requirement).returns(T.nilable(Gem::Version)) }
      def branch_lower_bound(req)
        req.min_version || req.requirements.filter_map { |op, v| v if op == "=" }.min
      end

      sig { override.returns(T::Array[Dependabot::Dependency]) }
      def updated_dependencies_after_full_unlock
        raise NotImplementedError
      end

      sig do
        params(
          chart_name: String,
          repo_name: T.nilable(String),
          repo_url: T.nilable(String)
        ).returns(T.nilable(Gem::Version))
      end
      def fetch_releases_with_helm_cli(chart_name, repo_name, repo_url)
        Dependabot.logger.info("Attempting to search for #{chart_name} using helm CLI")
        releases = fetch_chart_releases(chart_name, repo_name, repo_url)

        return nil unless releases && !releases.empty?

        valid_releases = filter_valid_releases(releases)
        return nil if valid_releases.empty?

        if cooldown_enabled?
          valid_releases =  latest_version_resolver
                            .fetch_tag_and_release_date_helm_chart(valid_releases, repo_name, chart_name)
        end
        highest_release = valid_releases.max_by { |release| version_class.new(T.cast(release["version"], String)) }
        Dependabot.logger.info(
          "Found latest version #{T.must(highest_release)['version']} for #{chart_name} using helm search"
        )
        version_class.new(T.cast(T.must(highest_release)["version"], String))
      end

      sig do
        params(index: T.nilable(T::Hash[String, Object]), chart_name: String)
          .returns(T.nilable(T::Array[T::Hash[String, Object]]))
      end
      def chart_entries_from_index(index, chart_name)
        entries = T.cast(index&.fetch("entries", nil), T.nilable(T::Hash[String, Object]))
        T.cast(entries&.fetch(chart_name, nil), T.nilable(T::Array[T::Hash[String, Object]]))
      end

      sig { params(chart_name: String, repo_url: T.nilable(String)).returns(T.nilable(Gem::Version)) }
      def fetch_releases_from_index(chart_name, repo_url)
        Dependabot.logger.info("Falling back to index.yaml search for #{chart_name}")
        return nil unless repo_url

        index_url = build_index_url(repo_url)
        index = fetch_helm_chart_index(index_url)
        chart_entries = chart_entries_from_index(index, chart_name)
        return nil unless chart_entries

        all_versions = chart_entries.map { |entry| T.cast(entry["version"], String) }
        Dependabot.logger.info("Found #{all_versions.length} versions for #{chart_name} in index.yaml")

        valid_versions = filter_valid_versions(all_versions)
        if cooldown_enabled?
          # Filter out versions that are in cooldown period
          valid_versions = latest_version_resolver.fetch_tag_and_release_date_helm_chart_index(
            index_url,
            valid_versions,
            chart_name
          )
        end
        Dependabot.logger.info("After filtering, found #{valid_versions.length} valid versions for #{chart_name}")

        return nil if valid_versions.empty?

        highest_version = valid_versions.map { |v| version_class.new(v) }.max
        Dependabot.logger.info("Highest valid version for #{chart_name} is #{highest_version}")

        highest_version
      end

      sig { params(releases: T::Array[T::Hash[String, Object]]).returns(T::Array[T::Hash[String, Object]]) }
      def filter_valid_releases(releases)
        # Compare against current_version (the anchored floor) rather than
        # dependency.version: for a range constraint (">=1.0.0 <2.0.0") the raw
        # version string isn't a single parseable version.
        newer = releases.reject do |release|
          release_version = T.cast(release["version"], String)
          chart_prerelease?(release_version) || version_class.new(release_version) <= current_version
        end
        filtered = newer.reject do |release|
          release_version = version_class.new(T.cast(release["version"], String))
          helm_ignore_requirements.any? { |r| r.satisfied_by?(release_version) }
        end

        record_ignore_outcome(newer: newer.any?, surviving: filtered.any?)
        filtered
      end

      # Chart versions are SemVer, so a hyphen before any build metadata marks a
      # pre-release. Helm::Version can't tell: it borrows Docker's tag-suffix
      # stripping, so "2.6.0-rc.1" parses as 2.6.0 and "0.0.9-44.e3b4439" as
      # 0.0.9.44.e3b4439, either of which would be proposed and written back as a
      # version that was never published. Hence the check on the raw string,
      # before version_class.new. A pre-release current version is not exempt:
      # its newer pre-releases would be misread the same way.
      sig { params(version: String).returns(T::Boolean) }
      def chart_prerelease?(version)
        version.split("+", 2).first.to_s.include?("-")
      end

      # OCI tags are compared with SemVer ordering, so pre-releases can be ranked
      # correctly there. They are still only offered when a pre-release is already
      # pinned, matching how other ecosystems treat pre-releases.
      sig { returns(T::Boolean) }
      def installed_chart_prerelease?
        chart_constraints.any? { |constraint| chart_constraint_prerelease_versions(constraint).any? }
      end

      # Ignore conditions have to be parsed by Helm::Requirement here, not by the
      # requirement class registered for helm: that is Docker::Requirement, whose
      # #satisfied_by? is typed for Docker::Version and raises on the
      # Helm::Version candidates below.
      #
      # This deliberately does not override the public #ignore_requirements.
      # Base#can_update? compares that list against
      # requirement_class.new(">= 0"), and a Helm::Requirement there puts a
      # Helm::Version up against a plain Gem::Version, which Helm::Version#<=>'s
      # sig rejects. So the registered class keeps serving Base, and only the
      # filtering below uses the Helm parser.
      sig { returns(T::Array[Dependabot::Requirement]) }
      def helm_ignore_requirements
        @helm_ignore_requirements ||= T.let(
          ignored_versions.flat_map { |req| Helm::Requirement.requirements_array(req) },
          T.nilable(T::Array[Dependabot::Requirement])
        )
      end

      # The updater needs AllVersionsIgnored to tell "everything newer was
      # ignored" from "nothing newer exists", but the decision cannot be made
      # in the filters: a source that filters everything out returns nil so the
      # next source gets a turn, and its list may well contain a version this
      # one never saw. So each source only records what it saw, and
      # fetch_latest_chart_version raises once the sources are exhausted.
      sig { params(newer: T::Boolean, surviving: T::Boolean).void }
      def record_ignore_outcome(newer:, surviving:)
        @all_newer_ignored = T.let(
          (@all_newer_ignored || false) || (newer && !surviving),
          T.nilable(T::Boolean)
        )
      end

      sig { returns(T::Boolean) }
      def all_newer_ignored?
        @all_newer_ignored == true
      end

      sig { params(repo_url: String).returns(String) }
      def build_index_url(repo_url)
        repo_url_trimmed = repo_url.strip.chomp("/")
        normalized_repo_url = repo_url_trimmed.gsub("oci://", "https://")

        "#{normalized_repo_url}/index.yaml"
      end

      sig { override.returns(T::Boolean) }
      def latest_version_resolvable_with_full_unlock?
        false
      end

      sig { params(requirements_to_unlock: T.nilable(Symbol)).returns(T::Boolean) }
      def version_can_update?(requirements_to_unlock:)
        latest = latest_version
        return false unless latest
        # Non-chart deps (docker images) keep the base behavior — including its
        # nilable current_version handling.
        return super unless dependency_type == :helm_chart

        newer = if latest.is_a?(ImageTag)
                  chart_version_is_newer?(T.must(latest.to_s))
                else
                  version_class.new(latest.to_s) > T.must(current_version)
                end
        return false unless newer

        # For a chart dependency, an "update" means the authored Chart.yaml
        # constraint actually changes. The RequirementsUpdater deliberately
        # leaves some constraints untouched (an in-range comparator/hyphen range,
        # or an OR range already satisfied by the latest version), so gate on
        # whether it would produce a different constraint. Otherwise can_update?
        # promises a change the file updater can't make, and it raises
        # "Expected content to change!" on the unchanged Chart.yaml.
        chart_requirement_changes?
      end

      # Whether running the authored chart constraint through the
      # RequirementsUpdater yields a different constraint string for *any*
      # requirement. A dependency may carry several requirements (same chart
      # name across files/entries); an update is warranted if even one changes.
      sig { returns(T::Boolean) }
      def chart_requirement_changes?
        chart_reqs = dependency.requirements.select { |r| r.metadata_symbol("type") == :helm_chart }
        chart_reqs = dependency.requirements if chart_reqs.empty?
        return true if chart_reqs.empty?

        chart_reqs.any? do |req|
          updated_chart_requirement(req).requirement.to_s != chart_constraint_for(req)
        end
      end

      sig { returns(T.nilable(T.any(String, Gem::Version))) }
      def fetch_latest_version
        case dependency_type
        when :helm_chart
          fetch_latest_chart_version
        when :docker_image
          fetch_latest_image_version
        else
          Gem::Version.new(dependency.version)
        end
      end

      sig { returns(Symbol) }
      def dependency_type
        req = dependency.requirements.first
        type = T.must(req).metadata_symbol("type")

        type || :unknown
      end

      sig do
        params(
          chart_name: String,
          repo_name: T.nilable(String),
          repo_url: T.nilable(String)
        ).returns(T.nilable(T::Array[T::Hash[String, Object]]))
      end
      def fetch_chart_releases(chart_name, repo_name = nil, repo_url = nil)
        Dependabot.logger.info("Fetching releases for Helm chart: #{chart_name}")

        if repo_name && repo_url
          begin
            Helpers.add_repo(repo_name, repo_url)
            Helpers.update_repo
          rescue StandardError => e
            Dependabot.logger.error("Error adding/updating Helm repository: #{e.message}")
          end
        end

        begin
          search_command = repo_name ? "#{repo_name}/#{chart_name}" : chart_name
          Dependabot.logger.info("Searching for: #{search_command}")

          json_output = Helpers.search_releases(search_command)
          return nil if json_output.empty?

          releases = JSON.parse(json_output)
          Dependabot.logger.info("Found #{releases.length} releases for #{chart_name}")
          releases
        rescue StandardError => e
          Dependabot.logger.error("Error fetching chart releases: #{e.message}")
          nil
        end
      end

      sig { returns(T.nilable(Gem::Version)) }
      def fetch_latest_chart_version
        chart_name = dependency.name
        repo_url = dependency.requirements.first&.source_string("registry")
        repo_name = extract_repo_name(repo_url)
        releases = fetch_releases_with_helm_cli(chart_name, repo_name, repo_url)
        return releases if releases

        return fetch_oci_chart_version(chart_name, repo_url) if repo_url&.start_with?("oci://")

        from_index = fetch_releases_from_index(chart_name, repo_url)
        return from_index if from_index

        # Every source came up empty. If at least one of them had newer versions
        # that an ignore rule removed, that is a different answer than "there is
        # nothing newer", and the updater handles the two differently.
        raise Dependabot::AllVersionsIgnored if raise_on_ignored && all_newer_ignored?

        nil
      end

      sig { params(chart_name: String, repo_url: String).returns(T.nilable(Gem::Version)) }
      def fetch_oci_chart_version(chart_name, repo_url)
        oci_result = fetch_latest_oci_tag(chart_name, repo_url)
        return oci_result.version if oci_result.version

        raise Dependabot::AllVersionsIgnored if raise_on_ignored && all_newer_ignored?

        nil
      end

      sig { params(chart_name: String, repo_url: String).returns(OciTagScanResult) }
      def fetch_latest_oci_tag(chart_name, repo_url)
        tags = fetch_oci_tags(chart_name, repo_url)
        return OciTagScanResult.new(version: nil) unless tags && !tags.empty?

        oci_repo = "#{repo_url.delete_prefix('oci://').chomp('/')}/#{chart_name}"
        newer_tags = tags.select do |tag|
          tag.match?(OCI_TAG_VERSION) && chart_version_is_newer?(tag) &&
            (installed_chart_prerelease? || !parse_oci_tag_version(tag).prerelease)
        end
        prioritized_tags = prioritize_unignored_oci_tags(sort_versions_descending(newer_tags))
        candidate_tags = prioritized_tags.take(MAX_OCI_TAGS_TO_CHECK)
        return OciTagScanResult.new(version: nil) if candidate_tags.empty?

        resolve_latest_oci_chart_tag(oci_repo, candidate_tags)
      end

      sig { params(oci_repo: String, candidate_tags: T::Array[String]).returns(OciTagScanResult) }
      def resolve_latest_oci_chart_tag(oci_repo, candidate_tags)
        chart_tags = []
        manifest_fetch_error = T.let(nil, T.nilable(StandardError))
        candidate_tags.each do |tag|
          chart_tag = verified_oci_chart_tag(oci_repo, tag, chart_tags)
          if chart_tag.is_a?(StandardError)
            Dependabot.logger.error("Error fetching OCI manifest for tag #{tag}: #{chart_tag.message}")
            manifest_fetch_error ||= chart_tag
          elsif chart_tag
            Dependabot.logger.info("Highest valid OCI tag for #{oci_repo} is #{chart_tag}")
            return OciTagScanResult.new(version: ImageTag.new(chart_tag))
          end
        end

        raise manifest_fetch_error if manifest_fetch_error && chart_tags.empty?

        if chart_tags.empty?
          Dependabot.logger.debug("No Helm chart found among the #{MAX_OCI_TAGS_TO_CHECK} newest OCI tags")
          return OciTagScanResult.new(version: nil)
        end

        valid_chart_tags = filter_valid_oci_chart_versions(chart_tags)
        return OciTagScanResult.new(version: nil) if valid_chart_tags.empty?

        OciTagScanResult.new(version: nil)
      end

      sig do
        params(oci_repo: String, tag: String, chart_tags: T::Array[String])
          .returns(T.nilable(T.any(String, StandardError)))
      end
      def verified_oci_chart_tag(oci_repo, tag, chart_tags)
        manifest = fetch_oci_manifest_or_error(oci_repo, tag)
        return manifest if manifest.is_a?(StandardError)

        parsed_manifest = JSON.parse(manifest)
        return nil unless parsed_manifest.is_a?(Hash) && helm_chart_manifest?(parsed_manifest)

        chart_tags << tag
        valid_chart_tags = filter_valid_oci_chart_versions(chart_tags)
        return nil unless valid_chart_tags.include?(tag)
        return nil if chart_in_cooldown?(parsed_manifest)

        tag
      rescue JSON::ParserError
        nil
      end

      sig { params(oci_repo: String, tag: String).returns(T.any(String, StandardError)) }
      def fetch_oci_manifest_or_error(oci_repo, tag)
        fetch_oci_manifest(oci_repo, tag)
      rescue StandardError => e
        e
      end

      sig { params(parsed: T::Hash[String, Object]).returns(T::Boolean) }
      def helm_chart_manifest?(parsed)
        return false if parsed.key?("schemaVersion") && parsed["schemaVersion"] != 2
        return false if parsed["manifests"].is_a?(Array)
        return false if parsed["blobs"].is_a?(Array)

        manifest_media_type = parsed["mediaType"]
        return false if manifest_media_type && !OCI_MANIFEST_MEDIA_TYPES.include?(manifest_media_type)

        config = parsed["config"]
        return false unless config.is_a?(Hash)

        config["mediaType"] == "application/vnd.cncf.helm.config.v1+json"
      end

      sig { params(parsed: T::Hash[String, Object]).returns(T::Boolean) }
      def chart_in_cooldown?(parsed)
        return false unless cooldown_enabled?

        annotations = parsed["annotations"]
        return false unless annotations.is_a?(Hash)

        release_date = annotations["org.opencontainers.image.created"]
        return false unless release_date.is_a?(String)

        latest_version_resolver.check_if_version_in_cooldown_period?(release_date)
      end

      sig { params(versions: T::Array[String]).returns(T::Array[String]) }
      def sort_versions_descending(versions)
        sorted = versions.each_with_index.sort do |(left, left_index), (right, right_index)|
          comparison = compare_oci_tag_versions(left, right)
          comparison.zero? ? right_index <=> left_index : comparison
        end
        sorted.reverse.map { |version, _index| version }
      end

      sig { params(left: String, right: String).returns(Integer) }
      def compare_oci_tag_versions(left, right)
        compare_oci_tag_versions_parsed(parse_oci_tag_version(left), parse_oci_tag_version(right))
      end

      sig { params(left: OciTagVersion, right: OciTagVersion).returns(Integer) }
      def compare_oci_tag_versions_parsed(left, right)
        [left.release_segments.length, right.release_segments.length].max.times do |index|
          left_segment = left.release_segments[index] || 0
          right_segment = right.release_segments[index] || 0
          return left_segment <=> right_segment unless left_segment == right_segment
        end

        compare_oci_prereleases(left.prerelease, right.prerelease)
      end

      sig do
        params(
          left: T.nilable(T::Array[T.any(Integer, String)]),
          right: T.nilable(T::Array[T.any(Integer, String)])
        ).returns(Integer)
      end
      def compare_oci_prereleases(left, right)
        return 0 if left.nil? && right.nil?
        return 1 if left.nil?
        return -1 if right.nil?

        left_identifiers = left
        right_identifiers = right
        [left_identifiers.length, right_identifiers.length].min.times do |index|
          comparison = compare_oci_prerelease_identifiers(
            T.must(left_identifiers[index]),
            T.must(right_identifiers[index])
          )
          return comparison unless comparison.zero?
        end

        left_identifiers.length <=> right_identifiers.length
      end

      sig { params(left: T.any(Integer, String), right: T.any(Integer, String)).returns(Integer) }
      def compare_oci_prerelease_identifiers(left, right)
        return left <=> right if left.is_a?(Integer) && right.is_a?(Integer)
        return -1 if left.is_a?(Integer)
        return 1 if right.is_a?(Integer)

        T.must(left <=> right)
      end

      sig { params(tag: String).returns(OciTagVersion) }
      def parse_oci_tag_version(tag)
        match = tag.match(OCI_TAG_VERSION)
        return parse_numeric_oci_tag(match) if match

        parse_fallback_oci_tag(tag)
      end

      sig { params(match: MatchData).returns(OciTagVersion) }
      def parse_numeric_oci_tag(match)
        prerelease = match[:prerelease]&.split(".")&.map do |identifier|
          identifier.match?(/\A\d+\z/) ? identifier.to_i : identifier
        end
        OciTagVersion.new(
          release_segments: T.must(match[:release]).split(".").map(&:to_i),
          prerelease: prerelease
        )
      end

      sig { params(tag: String).returns(OciTagVersion) }
      def parse_fallback_oci_tag(tag)
        release_segments = T.let([], T::Array[Integer])
        prerelease = T.let([], T::Array[T.any(Integer, String)])
        oci_tag_sort_version(tag).segments.each do |segment|
          identifier = segment.to_s
          if prerelease.empty? && identifier.match?(/\A\d+\z/)
            release_segments << identifier.to_i
          else
            prerelease << (identifier.match?(/\A\d+\z/) ? identifier.to_i : identifier)
          end
        end
        OciTagVersion.new(
          release_segments: release_segments,
          prerelease: prerelease.empty? ? nil : prerelease
        )
      end

      sig { params(tag: String).returns(Gem::Version) }
      def oci_tag_sort_version(tag)
        version = tag.sub(/\A[vV]/, "").split("+", 2).first
        Gem::Version.new(T.must(version))
      rescue ArgumentError
        normalized_version = version_class.new(tag).to_s.split("+", 2).first
        Gem::Version.new(T.must(normalized_version))
      end

      # Use ignore conditions to prioritize the bounded manifest probes, not to
      # discard tags. They only count as ignored after a manifest confirms they
      # are charts; image tags must not affect ignore accounting.
      sig { params(tags: T::Array[String]).returns(T::Array[String]) }
      def prioritize_unignored_oci_tags(tags)
        unignored, ignored = tags.partition do |tag|
          helm_ignore_requirements.none? { |requirement| requirement.satisfied_by?(version_class.new(tag)) }
        end
        unignored + ignored
      end

      sig { params(chart_name: String, repo_url: String).returns(T.nilable(T::Array[String])) }
      def fetch_oci_tags(chart_name, repo_url)
        Dependabot.logger.info("Fetching OCI tags for #{repo_url}")
        oci_registry = repo_url.gsub("oci://", "")

        release_tags = Helpers.fetch_oci_tags("#{oci_registry}/#{chart_name}").split("\n")
        # Filter out tags that are not valid versions (e.g., SHA256 hashes, .sig, .att, .metadata files)
        release_tags = release_tags.select do |tag|
          # Skip tags that start with "sha256-" or end with .sig, .att, or .metadata
          next false if tag.start_with?("sha256-") || tag.end_with?(".sig", ".att", ".metadata")

          # Use Version.correct? to check if the tag is a valid version
          version_class.correct?(tag)
        end
        release_tags.map { |tag| tag.tr("_", "+") }
      end

      sig { params(repo_url: String, tag: String).returns(String) }
      def fetch_oci_manifest(repo_url, tag)
        @oci_manifest_responses ||= T.let({}, T.nilable(T::Hash[String, T.any(String, StandardError)]))
        cache = @oci_manifest_responses
        oci_tag = tag.tr("+", "_")
        cache_key = "#{repo_url}:#{oci_tag}"
        cached_response = cache[cache_key]
        raise cached_response if cached_response.is_a?(StandardError)
        return cached_response if cached_response.is_a?(String)

        begin
          cache[cache_key] = Helpers.fetch_tags_with_release_date_using_oci(repo_url, oci_tag)
        rescue StandardError => e
          cache[cache_key] = e
          raise
        end
      end

      sig { params(repo_url: T.nilable(String)).returns(T.nilable(String)) }
      def extract_repo_name(repo_url)
        return nil unless repo_url

        name = repo_url.gsub(%r{^https?://}, "")
        name = name.chomp("/")
        name = name.gsub(/[^a-zA-Z0-9-]/, "-")
        name = "repo-#{name}" unless name.match?(/^[a-zA-Z0-9]/)

        name
      end

      sig { params(index_url: String).returns(T.nilable(T::Hash[String, Object])) }
      def fetch_helm_chart_index(index_url)
        Dependabot.logger.info("Fetching Helm chart index from #{index_url}")

        response = Excon.get(
          index_url,
          idempotent: true,
          middlewares: Excon.defaults[:middlewares] + [Excon::Middleware::RedirectFollower]
        )

        Dependabot.logger.info("Received response from #{index_url} with status #{response.status}")
        parsed_result = YAML.safe_load(response.body)

        unless parsed_result.is_a?(Hash)
          raise Dependabot::DependencyFileNotParseable, "Expected YAML to parse into a Hash, got String instead"
        end

        parsed_result
      rescue Excon::Error => e
        Dependabot.logger.error("Error fetching Helm index from #{index_url}: #{e.message}")
        nil
      rescue StandardError => e
        Dependabot.logger.error("Error parsing Helm index: #{e.message}")
        nil
      end

      sig { params(all_versions: T::Array[String]).returns(T::Array[String]) }
      def filter_valid_versions(all_versions)
        newer = all_versions.reject do |version|
          chart_prerelease?(version) || version_class.new(version) <= current_version
        end
        filtered = newer.reject do |version|
          helm_ignore_requirements.any? { |r| r.satisfied_by?(version_class.new(version)) }
        end

        record_ignore_outcome(newer: newer.any?, surviving: filtered.any?)
        filtered
      end

      sig { params(all_versions: T::Array[String]).returns(T::Array[String]) }
      def filter_valid_oci_chart_versions(all_versions)
        newer = all_versions.select { |version| chart_version_is_newer?(version) }
        filtered = newer.reject do |version|
          helm_ignore_requirements.any? { |r| r.satisfied_by?(version_class.new(version)) }
        end

        record_ignore_outcome(newer: newer.any?, surviving: filtered.any?)
        filtered
      end

      sig { returns(T.nilable(Gem::Version)) }
      def fetch_latest_image_version
        docker_dependency = build_docker_dependency

        docker_cooldown = docker_cooldown_options

        Dependabot.logger.info("Delegating to Docker UpdateChecker for image: #{docker_dependency.name}")

        docker_checker = if docker_cooldown
                           Dependabot::UpdateCheckers.for_package_manager("docker").new(
                             dependency: docker_dependency,
                             dependency_files: dependency_files,
                             credentials: credentials,
                             ignored_versions: ignored_versions,
                             security_advisories: security_advisories,
                             raise_on_ignored: raise_on_ignored,
                             update_cooldown: docker_cooldown
                           )
                         else
                           Dependabot::UpdateCheckers.for_package_manager("docker").new(
                             dependency: docker_dependency,
                             dependency_files: dependency_files,
                             credentials: credentials,
                             ignored_versions: ignored_versions,
                             security_advisories: security_advisories,
                             raise_on_ignored: raise_on_ignored
                           )
                         end

        latest_version = docker_checker.latest_version

        Dependabot.logger.info("Docker UpdateChecker found latest version: #{latest_version || 'none'}")

        return unless docker_checker.can_update?(requirements_to_unlock: :none)

        ImageTag.new(latest_version)
      end

      sig { params(tags: T::Array[String], repo_url: String).returns(T::Array[GitTagWithDetail]) }
      def fetch_tags_with_release_date_using_oci(tags, repo_url)
        git_tag_with_release_date = T.let([], T::Array[GitTagWithDetail])
        return git_tag_with_release_date if tags.empty?

        tags = tags.sort.reverse.take(150) # Limit to 150 tags for performance
        tags.each do |tag|
          # Since the oras registry uses "_" instead of "+", this is a workaround
          # to ensure the tag is correctly formatted for the OCI registry.
          # This is necessary because some tags may contain "+" which is not valid in OCI tags.

          temp_tag = tag.tr("+", "_")
          response = fetch_oci_manifest(repo_url, temp_tag)

          begin
            parsed_response = JSON.parse(response)
          rescue JSON::ParserError => e
            Dependabot.logger.error("Failed to parse JSON response for tag #{tag}: #{e.message}")
            next
          end
          git_tag_with_release_date << GitTagWithDetail.new(
            tag: tag,
            release_date: parsed_response.dig("annotations", "org.opencontainers.image.created")
          )
        rescue StandardError => e
          Dependabot.logger.error("Error in fetching details for tag #{tag}: #{e.message}")
        end
        git_tag_with_release_date
      end

      sig { returns(Dependabot::Dependency) }
      def build_docker_dependency
        requirement = T.must(dependency.requirements.first)
        path = requirement.source_string("path")
        name = dependency.name
        version = dependency.version

        if path
          parts = path.split(".")
          if parts.length > 1 && (parts.last == "tag" || parts.last == "image")
            # The actual image name might be in image.repository
            name = T.must(parts[0...-1]).join(".")
          end
        end

        registry = requirement.source_string("registry")
        # The parser folds a detected registry into the name (e.g. "quay.io/org/app"), but the
        # Docker checker builds the repository path from the name and the host from the registry.
        name = name.delete_prefix("#{registry}/") if registry

        Dependency.new(
          name: name,
          version: version,
          requirements: [{
            requirement: nil,
            groups: [],
            file: requirement.file,
            source: {
              registry: registry,
              tag: version
            }
          }],
          package_manager: "docker"
        )
      end

      # The Docker checker matches include/exclude against the shortened image name, so resolve
      # them here against the original Helm dependency name and delegate a pattern-free cooldown.
      sig { returns(T.nilable(Dependabot::Package::ReleaseCooldownOptions)) }
      def docker_cooldown_options
        cooldown = update_cooldown
        return nil if cooldown.nil? || !cooldown_enabled? || !cooldown.included?(dependency.name)

        Dependabot::Package::ReleaseCooldownOptions.new(
          default_days: cooldown.default_days,
          semver_major_days: cooldown.semver_major_days,
          semver_minor_days: cooldown.semver_minor_days,
          semver_patch_days: cooldown.semver_patch_days
        )
      end

      sig { returns(T::Boolean) }
      def cooldown_enabled?
        # This is a simple check to see if user has put cooldown days.
        # If not set, then we aassume user does not want cooldown.
        # Since Helm does not support Semver versioning, So option left
        # for the user is to set cooldown default days.
        return false if update_cooldown.nil?

        T.must(update_cooldown&.default_days).positive?
      end

      sig { returns(LatestVersionResolver) }
      def latest_version_resolver
        LatestVersionResolver.new(
          dependency: dependency,
          credentials: credentials,
          cooldown_options: update_cooldown
        )
      end
    end
  end
end
Dependabot::UpdateCheckers.register("helm", Dependabot::Helm::UpdateChecker)
