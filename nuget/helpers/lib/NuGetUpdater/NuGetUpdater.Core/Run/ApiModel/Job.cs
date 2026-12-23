using System.Collections.Immutable;
using System.IO.Enumeration;
using System.Text.Json;
using System.Text.Json.Serialization;

using NuGet.Versioning;

using NuGetUpdater.Core.Analyze;
using NuGetUpdater.Core.Utilities;

namespace NuGetUpdater.Core.Run.ApiModel;

public sealed record Job
{
    public string PackageManager { get; init; } = "nuget";

    public JobCommand Command { get; init; } = JobCommand.None;

    public ImmutableArray<AllowedUpdate> AllowedUpdates { get; init; } = [new AllowedUpdate()];

    [JsonConverter(typeof(NullAsBoolConverter))]
    public bool Debug { get; init; } = false;
    public ImmutableArray<DependencyGroup> DependencyGroups { get; init; } = [];

    [JsonConverter(typeof(NullAsEmptyStringArrayConverter))]
    public ImmutableArray<string> Dependencies { get; init; } = [];
    public string? DependencyGroupToRefresh { get; init; } = null;
    public ImmutableArray<PullRequest> ExistingPullRequests { get; init; } = [];
    public ImmutableArray<GroupPullRequest> ExistingGroupPullRequests { get; init; } = [];
    public Dictionary<string, object>? Experiments { get; init; } = null;
    public Condition[] IgnoreConditions { get; init; } = [];
    public bool LockfileOnly { get; init; } = false;
    public RequirementsUpdateStrategy? RequirementsUpdateStrategy { get; init; } = null;
    public ImmutableArray<Advisory> SecurityAdvisories { get; init; } = [];
    public bool SecurityUpdatesOnly { get; init; } = false;
    public required JobSource Source { get; init; }
    public bool UpdateSubdependencies { get; init; } = false;
    public bool UpdatingAPullRequest { get; init; } = false;
    public bool MultiEcosystemUpdate { get; init; } = false;
    public bool VendorDependencies { get; init; } = false;
    public bool RejectExternalCode { get; init; } = false;
    public bool RepoPrivate { get; init; } = false;
    public CommitOptions? CommitMessageOptions { get; init; } = null;
    public ImmutableArray<Dictionary<string, object>>? CredentialsMetadata { get; init; } = null;
    public Cooldown? Cooldown { get; init; } = null;

    /// <summary>
    /// When root-directory resolution replaced the job's directories in <see cref="Source"/>, maps each of the job's
    /// own directories to the root directories it resolved to. Empty when the directories weren't changed.
    /// </summary>
    [JsonIgnore]
    public ImmutableDictionary<string, ImmutableArray<string>> RootDirectoriesByOriginalDirectory { get; init; } =
        ImmutableDictionary<string, ImmutableArray<string>>.Empty;

    /// <summary>
    /// The directories the job was configured with, before root-directory resolution replaced them in
    /// <see cref="Source"/>. Empty when root directories weren't resolved.
    /// </summary>
    [JsonIgnore]
    public ImmutableArray<string> RawDirectoriesBeforeRootResolution { get; init; } = [];

    /// <summary>
    /// Every directory the job was configured with, including any that root-directory resolution replaced or that no
    /// longer exist in the repository. An open pull request can still be recorded under one of those. Wildcard patterns
    /// are returned as they were configured.
    /// </summary>
    public ImmutableArray<string> GetConfiguredDirectories()
    {
        var rawDirectories = RawDirectoriesBeforeRootResolution.IsEmpty
            ? GetRawDirectories()
            : RawDirectoriesBeforeRootResolution;
        return [.. rawDirectories, .. RootDirectoriesByOriginalDirectory.Keys];
    }

    public ImmutableArray<string> GetRawDirectories()
    {
        var builder = ImmutableArray.CreateBuilder<string>();
        if (Source.Directory is not null)
        {
            builder.Add(Source.Directory);
        }

        builder.AddRange((Source.Directories ?? []).Where(d => d is not null));
        if (builder.Count == 0)
        {
            builder.Add("/");
        }

        return builder.ToImmutable();
    }

    public ImmutableArray<string> GetAllDirectories(string repoRoot)
    {
        // where possible we want to maintain the order of the specified directories, so we have to manually handle each one
        var seenDirectories = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var rawDirectories = GetRawDirectories();
        var result = new List<string>();
        foreach (var directory in rawDirectories)
        {
            var expandedDirectories = PathHelper.GetMatchingDirectoriesUnder(repoRoot, directory, caseSensitive: false);
            foreach (var expanded in expandedDirectories)
            {
                if (seenDirectories.Add(expanded))
                {
                    result.Add(expanded);
                }
            }
        }

        return [.. result];
    }

    public ImmutableArray<DependencyGroup> GetRelevantDependencyGroups()
    {
        var appliesToKey = SecurityUpdatesOnly ? "security-updates" : "version-updates";
        var groups = DependencyGroups.Where(g => g.AppliesTo == appliesToKey)
            .ToImmutableArray();
        return groups;
    }

    public ImmutableArray<Tuple<string?, ImmutableArray<PullRequestDependency>>> GetAllExistingPullRequests()
    {
        var existingPullRequests = ExistingGroupPullRequests
            .Select(pr => Tuple.Create((string?)pr.DependencyGroupName, pr.Dependencies))
            .Concat(
                ExistingPullRequests
                .Select(pr => Tuple.Create((string?)null, pr.Dependencies)))
            .ToImmutableArray();
        return existingPullRequests;
    }

    public DependencyGroup? ResolveDependencyGroupToRefresh()
    {
        if (DependencyGroupToRefresh is null)
        {
            return null;
        }

        var exactGroup = FindConfiguredDependencyGroup(DependencyGroupToRefresh);
        if (exactGroup is not null)
        {
            return exactGroup.IsGroupedByDependencyName ? null : exactGroup;
        }

        var dynamicParent = DependencyGroups
            .Where(g => g.IsGroupedByDependencyName)
            .Where(g => DependencyGroupToRefresh.StartsWith($"{g.Name}/", StringComparison.OrdinalIgnoreCase))
            .OrderByDescending(g => g.Name.Length)
            .FirstOrDefault();
        if (dynamicParent is null)
        {
            return null;
        }

        var dependencyName = DependencyGroupToRefresh[(dynamicParent.Name.Length + 1)..];
        if (dependencyName.Length == 0 ||
            (Dependencies.Length > 0 && !Dependencies.Contains(dependencyName, StringComparer.OrdinalIgnoreCase)))
        {
            return null;
        }

        return dynamicParent.CreateDependencyNameSubgroup(dependencyName, DependencyGroupToRefresh);
    }

    public DependencyGroup? FindConfiguredDependencyGroup(string name)
    {
        return DependencyGroups.FirstOrDefault(g => g.Name == name) ??
            DependencyGroups.FirstOrDefault(g => g.Name.Equals(name, StringComparison.OrdinalIgnoreCase));
    }

    public Tuple<string?, ImmutableArray<PullRequestDependency>>? GetExistingPullRequestForDependencies(
        IEnumerable<ReportedDependencyWithDirectory> dependencies,
        bool considerVersions,
        bool treatEmptyDirectoryAsWildcard = false)
    {
        return GetExistingPullRequestForDependencies(dependencies, considerVersions, dependencyGroupName: null, matchGroupName: false, treatEmptyDirectoryAsWildcard);
    }

    public Tuple<string?, ImmutableArray<PullRequestDependency>>? GetExistingGroupPullRequestForDependencies(
        IEnumerable<ReportedDependencyWithDirectory> dependencies,
        bool considerVersions,
        string dependencyGroupName)
    {
        return GetExistingPullRequestForDependencies(dependencies, considerVersions, dependencyGroupName, matchGroupName: true, treatEmptyDirectoryAsWildcard: false);
    }

    /// <summary>
    /// Finds an open pull request for the named dependency group, regardless of which dependencies or versions it
    /// contains. A pull request whose dependencies all report a directory only counts when those directories are
    /// within <paramref name="jobDirectories"/>; one without directory information always counts. This mirrors
    /// <c>find_existing_group_pr</c> in the core updater. A job directory can also be a wildcard pattern, which covers
    /// matching directories whether or not they still exist.
    /// </summary>
    public GroupPullRequest? GetExistingGroupPullRequestForGroup(string dependencyGroupName, IEnumerable<string> jobDirectories)
    {
        var normalizedJobDirectories = jobDirectories
            .Select(NormalizeDirectory)
            .ToHashSet(StringComparer.OrdinalIgnoreCase);
        var jobDirectoryPatterns = normalizedJobDirectories
            .Where(d => d.Contains('*') || d.Contains('?'))
            .ToArray();
        bool IsJobDirectory(string directory) =>
            normalizedJobDirectories.Contains(directory) ||
            jobDirectoryPatterns.Any(p => PathHelper.MatchesDirectorySearchPattern(directory, p, caseSensitive: false));

        return ExistingGroupPullRequests.FirstOrDefault(pr =>
        {
            // group names are case-sensitive, so `Backend` and `backend` are separate groups
            if (!pr.DependencyGroupName.Equals(dependencyGroupName, StringComparison.Ordinal))
            {
                return false;
            }

            if (pr.Dependencies.Any(d => d.Directory is null))
            {
                // older pull requests didn't record directories
                return true;
            }

            return pr.Dependencies.All(d => IsJobDirectory(NormalizeDirectory(d.Directory!)));
        });
    }

    /// <summary>
    /// Whether an open pull request for a group other than <paramref name="dependencyGroupName"/> already updates the
    /// dependency in <paramref name="directory"/>. A pull request dependency without a directory matches any directory.
    /// After root-directory resolution, a pull request dependency recorded under one of the job's own directories also
    /// matches the root directories that directory resolved to.
    /// </summary>
    public bool IsDependencyInOtherGroupPullRequest(string dependencyName, string directory, string dependencyGroupName)
    {
        var normalizedDirectory = NormalizeDirectory(directory);
        var originalDirectoriesForThisDirectory = RootDirectoriesByOriginalDirectory
            .Where(kvp => kvp.Value.Any(root => NormalizeDirectory(root).Equals(normalizedDirectory, StringComparison.OrdinalIgnoreCase)))
            .Select(kvp => NormalizeDirectory(kvp.Key))
            .ToHashSet(StringComparer.OrdinalIgnoreCase);
        return ExistingGroupPullRequests
            .Where(pr => !pr.DependencyGroupName.Equals(dependencyGroupName, StringComparison.Ordinal))
            .SelectMany(pr => pr.Dependencies)
            .Any(d => d.DependencyName.Equals(dependencyName, StringComparison.OrdinalIgnoreCase) &&
                (d.Directory is null ||
                 NormalizeDirectory(d.Directory).Equals(normalizedDirectory, StringComparison.OrdinalIgnoreCase) ||
                 originalDirectoriesForThisDirectory.Contains(NormalizeDirectory(d.Directory))));
    }

    // `/`, `/.` and `src/../` all name the repository root, so `.` and `..` segments are resolved before comparing.
    // Directories are compared case-insensitively, as `GetAllDirectories` and discovery match them.
    private static string NormalizeDirectory(string directory)
    {
        var normalized = directory.Replace('\\', '/').NormalizeUnixPathParts();
        if (!normalized.StartsWith('/'))
        {
            normalized = $"/{normalized}";
        }

        return normalized;
    }

    private Tuple<string?, ImmutableArray<PullRequestDependency>>? GetExistingPullRequestForDependencies(
        IEnumerable<ReportedDependencyWithDirectory> dependencies,
        bool considerVersions,
        string? dependencyGroupName,
        bool matchGroupName,
        bool treatEmptyDirectoryAsWildcard)
    {
        var desiredDependencies = dependencies.ToArray();
        if (desiredDependencies.Any(d => d.Version is null))
        {
            return null;
        }

        bool NamesAndVersionsMatch(ReportedDependencyWithDirectory desiredDependency, PullRequestDependency existingDependency)
        {
            return desiredDependency.Name.Equals(existingDependency.DependencyName, StringComparison.OrdinalIgnoreCase) &&
                (!considerVersions ||
                    desiredDependency.Version!.Equals(existingDependency.DependencyVersion?.ToString(), StringComparison.OrdinalIgnoreCase));
        }

        bool DependenciesMatch(ReportedDependencyWithDirectory desiredDependency, PullRequestDependency existingDependency)
        {
            return NamesAndVersionsMatch(desiredDependency, existingDependency) &&
                (existingDependency.Directory is null ||
                    (treatEmptyDirectoryAsWildcard && existingDependency.Directory.Length == 0) ||
                    desiredDependency.Directory.Equals(existingDependency.Directory, StringComparison.Ordinal));
        }

        var existingPullRequests = GetAllExistingPullRequests();
        var existingPullRequest = existingPullRequests
            .FirstOrDefault(pr =>
            {
                if (matchGroupName &&
                    !string.Equals(pr.Item1, dependencyGroupName, StringComparison.OrdinalIgnoreCase))
                {
                    return false;
                }

                return desiredDependencies.All(desired => pr.Item2.Any(existing => DependenciesMatch(desired, existing))) &&
                    pr.Item2.All(existing => desiredDependencies.Any(desired => DependenciesMatch(desired, existing)));
            });
        return existingPullRequest;
    }

    public bool IsDependencyIgnoredByNameOnly(string dependencyName)
    {
        var packageNamesToIgnore = IgnoreConditions
            .Where(c => c.IsUnconditionalIgnore())
            .Select(c => c.DependencyName)
            .ToArray();
        var isIgnored = packageNamesToIgnore
            .Any(p => FileSystemName.MatchesSimpleExpression(p, dependencyName));
        return isIgnored;
    }

    public bool IsUpdatePermitted(Dependency dependency)
    {
        if (dependency.Version is null)
        {
            // if we don't know the version, there's nothing we can do
            return false;
        }

        var version = NuGetVersion.Parse(dependency.Version);
        var dependencyInfo = RunWorker.GetDependencyInfo(this, dependency, groupMatchers: [], allowCooldown: false);
        var isVulnerable = dependencyInfo.Vulnerabilities.Any(v => v.IsVulnerable(version));

        bool IsAllowed(AllowedUpdate allowedUpdate)
        {
            // check name restriction, if any
            if (!allowedUpdate.MatchesDependencyName(dependency.Name))
            {
                return false;
            }

            var isSecurityUpdate = allowedUpdate.UpdateType == UpdateType.Security || SecurityUpdatesOnly;
            if (isSecurityUpdate)
            {
                if (isVulnerable)
                {
                    // try to match to existing PR
                    var dependencyVersion = NuGetVersion.Parse(dependency.Version);
                    var existingPullRequests = GetAllExistingPullRequests()
                        .Where(pr => pr.Item2.Any(d => d.DependencyName.Equals(dependency.Name, StringComparison.OrdinalIgnoreCase) &&
                            d.DependencyVersion is not null &&
                            d.DependencyVersion >= dependencyVersion))
                        .ToArray();
                    if (existingPullRequests.Length > 0)
                    {
                        // found a matching pr...
                        if (UpdatingAPullRequest)
                        {
                            // ...and we've been asked to update it
                            return true;
                        }
                        else
                        {
                            // ...but no update requested => don't perform any update
                            return false;
                        }
                    }
                    else
                    {
                        // no matching pr...
                        if (UpdatingAPullRequest)
                        {
                            // ...but we've been asked to perform an update => no update possible
                            return false;
                        }
                        else
                        {
                            // ...and no update specifically requested => create new
                            return true;
                        }
                    }
                }

                return false;
            }
            else
            {
                // not a security update, so only update if...
                // ...we've been explicitly asked to update this
                if (Dependencies.Any(d => d.Equals(dependency.Name, StringComparison.OrdinalIgnoreCase)))
                {
                    return true;
                }

                // ...no specific update being performed, do it if it's a top-level dependency
                return dependency.IsTopLevel;
            }
        }

        var allowed = AllowedUpdates.Any(IsAllowed);
        return allowed;
    }
}

public class NullAsBoolConverter : JsonConverter<bool>
{
    public override bool Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        if (reader.TokenType == JsonTokenType.Null)
        {
            return false;
        }

        return reader.GetBoolean();
    }

    public override void Write(Utf8JsonWriter writer, bool value, JsonSerializerOptions options)
    {
        writer.WriteBooleanValue(value);
    }
}

public class NullAsEmptyStringArrayConverter : JsonConverter<ImmutableArray<string>>
{
    public override ImmutableArray<string> Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        if (reader.TokenType == JsonTokenType.Null)
        {
            return [];
        }

        return JsonSerializer.Deserialize<ImmutableArray<string>>(ref reader, options);
    }

    public override void Write(Utf8JsonWriter writer, ImmutableArray<string> value, JsonSerializerOptions options)
    {
        JsonSerializer.Serialize(writer, value, options);
    }
}
